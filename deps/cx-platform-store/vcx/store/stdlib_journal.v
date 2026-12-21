@[has_globals]
module store
import code {
	MatchEnv,
	apply_fn_value,
	authz_decide,
	authz_store_from_arg,
	builtin_is_impure,
	bus_attr,
	bus_attr_int,
	bus_int,
	bus_stamp_closeable,
	bus_str,
	crypto_random_octets,
	decode_datetime,
	did_key_bytes,
	did_key_from_seed,
	err_to_node,
	idem_drop_keys,
	idem_matching_keys,
	is_err_value,
	iterate,
	mk_err,
	mk_err_attrs,
	node_calls_impure_builtin,
	render_canonical,
	resolve_closure,
	secret_consume,
	select_path_on_node,
	time_datetime_node,
	cst_pin_refusal
cst_read_declared
cst_check_floor,
}

import cx
import cxstore
import crypto.ed25519
import crypto.rand as crand
import os
import sync
import sync.stdatomic
import time

// stdlib_journal.v — native primitives + in-process chain state for the
// `cx-platform/journal` append-only, hash-chained, tenant-partitioned event
// log + fold→state (spec/02-inprogress/xap/stdlib_journal.md).
//
// journal is a THIN module (N-IMPL-1): ordered append + fold + verify, built
// ON TOP of the shipped cx-platform/store (persistence) + cx-stdlib/hash (chain
// links) + cx-stdlib/crypto (snapshot signing). It adds NO new persistence,
// digest, or signing mechanism, and NO new capability — persistence is gated
// by store's existing capability model (a file:// journal needs read/write;
// mem:// is capability-free; remote needs net).
//
// STATE MODEL. A journal is mutable in-process state (an append advances a
// commit lock + head), which cannot be expressed as a pure CX value (CX
// values are immutable). So — exactly like stdlib_store.v — each open journal
// is a heap Journal registered in a process-global registry and referenced by
// an integer handle carried on the returned `[journal handle=N …]` element.
// The chain head (head-seq / head-hash) lives in the registry; append's "new
// tail" is modelled by mutating the registry record + persisting through the
// underlying store, never by in-place mutation of a CX value. Entries are
// persisted as docs in the underlying store (so a file:// journal survives
// across opens); the registry also caches the in-`seq`-order entry list so a
// read need not round-trip the store.
//
// FOUR-CHANNEL MODEL (code.md §9.1.2, spec §2.4–§2.5):
//   committed entry      → a present [entry] VALUE (value channel)
//   failed-precondition  → [err] (failure channel: stale-tail/closed/denied)
//   empty/out-of-range   → absence (empty node-set `()`), NEVER null
//   verify-invalid       → a present [verification valid=false …] VALUE (a
//                          FINDING, not a fault — SAP §1)
//
// The $fn-taking verbs (fold / fold-slice / fold-value / replay / dry-run /
// snapshot / fold-from) invoke a CX callable and MUST enforce its purity
// (CXER4611). They cannot route through the env-less stdlib_builtin chain;
// they are reached via journal_stdlib_builtin_env(name, args, mut env) from
// the env-aware dispatch path in eval.v (alongside fp/validate/prof/http),
// applying the callable with apply_fn_value and asserting purity with
// node_calls_impure_builtin over the closure body. Every other verb routes
// through the env-free journal_stdlib_builtin(name, args) chain in
// stdlib_dispatch.v.

// ── error band CXER4600–4649 (spec §8) ───────────────────────────────────

const jrn_err_open_failed     = 'cx-err:CXER4600' // E_JOURNAL_OPEN_FAILED
const jrn_err_not_found       = 'cx-err:CXER4601' // E_JOURNAL_NOT_FOUND
const jrn_err_algo_mismatch   = 'cx-err:CXER4602' // E_JOURNAL_ALGO_MISMATCH
const jrn_err_read_only       = 'cx-err:CXER4603' // E_JOURNAL_READ_ONLY
const jrn_err_stale_tail      = 'cx-err:CXER1114' // E_STORE_REF_CONFLICT (I1 row 15 / audit M21: CXER4604 RETIRED — optimistic-concurrency conflicts unify on the ONE ref-conflict code)
const jrn_err_chain_broken    = 'cx-err:CXER4605' // E_JOURNAL_CHAIN_BROKEN
const jrn_err_seq_out_range   = 'cx-err:CXER4606' // E_JOURNAL_SEQ_OUT_OF_RANGE
const jrn_err_hash_unsupported = 'cx-err:CXER4607' // E_JOURNAL_HASH_UNSUPPORTED
const jrn_err_event_unser     = 'cx-err:CXER4608' // E_JOURNAL_EVENT_UNSERIALIZABLE
const jrn_err_attr_invalid    = 'cx-err:CXER4609' // E_JOURNAL_ATTRIBUTION_INVALID
const jrn_err_arg_invalid     = 'cx-err:CXER4610' // E_JOURNAL_ARG_INVALID
const jrn_err_fold_impure     = 'cx-err:CXER4611' // E_JOURNAL_FOLD_IMPURE
const jrn_err_closed          = 'cx-err:CXER4612' // E_JOURNAL_CLOSED
const jrn_err_snap_sig        = 'cx-err:CXER4613' // E_JOURNAL_SNAPSHOT_SIG_INVALID
const jrn_err_snap_unsigned   = 'cx-err:CXER4614' // E_JOURNAL_SNAPSHOT_UNSIGNED
const jrn_err_snap_seq        = 'cx-err:CXER4615' // E_JOURNAL_SNAPSHOT_SEQ_MISMATCH
const jrn_err_retention       = 'cx-err:CXER4616' // E_JOURNAL_RETENTION_UNCOVERED

// I1 stream 19 (L38): the algo-neutral genesis sentinel — 'b3:GENESIS' was
// a blake3-tagged literal emitted on sha256 chains.
const jrn_genesis_prev = 'genesis:' // genesis sentinel prev-hash (§4.2)

// I1 stream 19 (L35): multiformats registry names — one registry everywhere.
const jrn_supported_algos = ['sha2-256', 'sha2-384', 'sha2-512', 'blake3']

// ── bounded entry cache (#1246) ───────────────────────────────────────────
//
// The store is the SOURCE OF TRUTH for entry text (the entry alias is the
// seq→doc index). A handle keeps a BOUNDED window of it — never the whole
// chain, which is what #1246 was: an `entries []string` that grew for the
// life of the handle, so a long-lived publisher held every entry it had ever
// written, in full canonical text, forever.
//
// The window is a ring indexed `seq % jrn_entry_cache_slots`, so it holds the
// most recent slots-worth of seqs a stream touched: O(1) put, O(1) get, no
// eviction bookkeeping, and a CONSTANT ceiling per stream regardless of chain
// length. A miss reads the store — correctness never depends on the cache.
//
// Entry text is immutable once written (the chain forbids rewriting a seq;
// a lawful shred destroys the PAYLOAD doc, which the read surface re-fetches
// on every hydrate), so a seq-keyed entry never goes stale.
//
// 512 slots = 8× the 64-entry checkpoint/pending window the xap cascade and
// the fabric pump work in (bench/xap runs `checkpoint-every: 64`), so a boot
// replay inside a checkpoint interval — and a consumer lagging up to eight of
// them — re-reads from memory, while a chain of any length still costs a
// fixed ~180 KB of entry text per live stream.
const jrn_entry_cache_slots = 512

@[heap]
struct JrnEntryCache {
mut:
	seqs  []int
	texts []string
}

// jrn_ecache_get answers the cached text for seq, or none. Slot 0 is never a
// false hit: seqs start at 1, so an unwritten slot's 0 matches no seq.
fn jrn_ecache_get(c &JrnEntryCache, seq int) ?string {
	if c == unsafe { nil } || c.seqs.len != jrn_entry_cache_slots {
		return none
	}
	i := seq % jrn_entry_cache_slots
	if c.seqs[i] != seq {
		return none
	}
	return c.texts[i]
}

// jrn_ecache_has reports whether the window holds seq's text (cx-private#2106: a read
// outside the window takes the entry as its node instead).
fn jrn_ecache_has(c &JrnEntryCache, seq int) bool {
	if _ := jrn_ecache_get(c, seq) {
		return true
	}
	return false
}

// jrn_ecache_put records one entry text, evicting whatever shared its slot.
//
// The slot is INVALIDATED before the text is written and re-tagged after, so
// the worst a reader outside the journal's own funnel (the authz and
// coordination surfaces read a stream's range under their own locks, not
// j.jmu) can observe is a MISS — which costs a store read — never a seq
// tagged with someone else's text. Correctness never depends on a hit.
fn jrn_ecache_put(c &JrnEntryCache, seq int, text string) {
	if c == unsafe { nil } {
		return
	}
	mut m := &JrnEntryCache(unsafe { nil })
	m = c
	if m.seqs.len != jrn_entry_cache_slots {
		m.texts = []string{len: jrn_entry_cache_slots}
		m.seqs = []int{len: jrn_entry_cache_slots}
	}
	i := seq % jrn_entry_cache_slots
	m.seqs[i] = 0
	m.texts[i] = text
	m.seqs[i] = seq
}

// jrn_ecache_bytes is one window's resident entry text.
fn jrn_ecache_bytes(c &JrnEntryCache) int {
	if c == unsafe { nil } {
		return 0
	}
	mut n := 0
	for t in c.texts {
		n += t.len
	}
	return n
}

// jrn_ecache_count is one window's resident entry COUNT (occupied slots).
fn jrn_ecache_count(c &JrnEntryCache) int {
	if c == unsafe { nil } {
		return 0
	}
	mut n := 0
	for s in c.seqs {
		if s != 0 {
			n++
		}
	}
	return n
}

// ── registry ──────────────────────────────────────────────────────────────

// Journal is the in-process state for one open `[journal]` handle. The chain
// head (head_seq / head_hash) lives here; the ENTRY TEXT lives in the store
// (#1246) — the handle keeps only a BOUNDED window of it, jrn_entry_cache_slots
// wide, refilled by seq through the entry alias on a miss.
// The commit lock is the single-threaded mutation discipline (§2.1). `store_id`
// is the underlying store handle (mem:// or file://); `owns_store` records
// whether `close` should also close the store (an `open` owns it; an `attach`
// does not — §3.1).
@[heap]
pub struct Journal {
pub mut:
	// cx-platform-store#175 step 2 (JUDGE (ii) 18:16 ET 12-11): opened with lane "run" — its pages
	// over a store-journal-served session take the daemon's run lane; otherwise the documents form,
	// as on store main 880dfa4f
	run_lane bool
	// cx-private#784 S2 (distributed_store §5.2): the replication group the
	// journal's appends go to — the daemon at the open URL, or the
	// leaseholder its refusals name (journal-append over the store wire);
	// set per request on a journal routed by the placement (§5.4)
	group string
	// its voters' URLs (xsp://host:port), tried in turn when a daemon is
	// unreachable (the `group-voters` open option, space-separated)
	group_voters []string
	tenant     string
	store_id   int
mut:
	// how this handle reads (the `group-read` open option, §5.2 Reads):
	// `replica` (the daemon it is opened on, as it stands), `linearizable`
	// (the leaseholder, after its read barrier) or `own-writes` (any voter,
	// at the head-set of this handle's acknowledged appends)
	group_read string
	// the head-set of this handle's acknowledged appends: stream -> seq
	group_heads map[string]i64
	// the resolutions a transaction committed in one round trip still owes
	// this handle's group (distributed_store.md §5.3): each request to the
	// group carries them until their own answers come back
	owed []&JrnOwed
	// the newest stamp the handle writing through this journal has seen
	// (a store over groups, distributed_store.md §5.5 Insertion order): each
	// append carries it as `seen=`, and the leaseholder stamps above it
	seen GrpHlc
	// cx-platform-store#175: a handle the XSP daemon attached to run a served append-all —
	// its batch takes the documents form (entry documents and pointers, the head alias), which
	// a client on the object wire reads and appends after; never the run lane, whose frames and
	// run head that client does not see
	served bool
	// `{placement: true}` (distributed_store.md §5.4): each append and read
	// goes to the group the placement routes its aggregate to; the placement
	// as this handle last read it, the placement group's voters, and each
	// group's leaseholder as last found
	placed       bool
	place        &GrpPlacement = unsafe { nil }
	place_h      cx.Node
	place_open   bool
	place_voters []string
	group_leads  map[string]string
	// a stream whose cached head this handle keeps (distributed_store.md
	// §5.4): a group's apply on a daemon voting in two groups decides its own
	// appends of an aggregate against its own head while a move's ingest has
	// written the aggregate's entries here ahead of it — no refresh from the
	// durable head, and the head alias advanced only past it
	pin_on bool
	pin    string
	// a head-set every read waits for besides (the `group-at` open option:
	// `<stream>=<seq>` or a bare `<seq>` for the default stream, space-
	// separated), and how long a voter waits for it (`group-wait-ms`)
	group_at      map[string]i64
	group_wait_ms string
	// the voter that last took this handle's append (the leaseholder, as far
	// as the handle knows), and one session per voter URL it has reached:
	// a retry or a refusal's leader reuses a session, never a new handshake
	group_lead  string
	group_peers map[string]&RemoteBackend
	hash_algo  string
	read_only  bool
	is_open    bool
	owns_store bool
	head_seq   int
	head_hash  string
	// cx-platform-store#213 C1: the default stream's alias key strings, joined once
	def_keys JrnKeys
	// base_seq is the RETAINED FLOOR: the seq BEFORE this chain's first
	// retained entry. A genesis chain has base_seq=0 (its first entry is
	// seq=1). A COMPACTED segment starts at the retention boundary B, so
	// base_seq=B and its first entry is seq=B+1 — the seam (§4.10). The seam
	// entry's prev-hash anchors to the snapshot anchor.
	base_seq int
	// seam_anchor is the prev-hash the first retained entry must link to: the
	// genesis sentinel for a fresh chain, or the snapshot anchor-hash at a
	// compaction seam (§4.10).
	seam_anchor string
	// ecache is this stream's BOUNDED entry-text window (#1246). Never the
	// chain: a fixed jrn_entry_cache_slots ring, refilled from the store.
	ecache &JrnEntryCache = unsafe { nil }
	// named holds the per-aggregate streams (§2.1.1). The flat fields above are
	// the `:default` stream and remain byte-identical to the pre-stream module;
	// every NAMED stream is its own independent chain here, keyed by stream name.
	// A stream is the unit of contention/ordering — disjoint streams are
	// independent chains with their own seq/head (R2, stdlib_journal.md §2.1.1).
	named map[string]&StreamState
	// named_lazy — a reopen has not loaded the named streams (cx-private#2037
	// W2): `named` holds only those touched since, each loaded from its head
	// alias on first touch (jrn_named_get); a walk of every stream loads them
	// all first (jrn_named_all)
	named_lazy bool
	// named_cap — CX_2037_JCAP, read once at the open (cx-private#2037 LEVERS
	// P2X): a lazy handle keeps at most jrn_named_keep loaded named streams a
	// stripe (jrn_named_trim). CX_2037_JCAP=0: every stream touched since the
	// open stays loaded for the handle's life, as before the cap.
	named_cap bool
	// head_seen — per head alias, `<doc hash>|<cached head hash>`: the head
	// doc this instance's cache already covers (one it read in
	// jrn_refresh_head or wrote as its own append's head) and the cached head
	// it covered it with. The head doc is content-addressed and the cache is
	// forward-only, so an unchanged alias needs no doc read (#784 S0: the
	// read + parse was ~24 % of a journal append's thread).
	head_seen map[string]string
	// decl_memo — per stream name, the adapter declaration this handle's
	// appends last read (jrn_declared_writer_memo; under the store's op-lock)
	decl_memo map[string]JrnDeclMemo
	// pend — the appends of this handle that have let its jmu go for their
	// group commit and not yet advanced its head (cx-private#2037 W1, W=64):
	// each is applied by the next op that holds the jmu (jrn_pend_sweep), not
	// by its own thread taking the jmu a second time. Under jmu.
	pend []&JrnPend
	// jmu serializes ALL ops on THIS journal instance (#642): the head
	// state and the named-stream map are shared mutable state, and
	// the fabric daemon's pump now reads (journal-since) CONCURRENTLY with
	// the sequencer's appends — before #642 the daemon's global srv.mu
	// serialized every journal touch, which made every consumer's re-pump
	// render block every publisher. Taken by the journal_stdlib_builtin
	// dispatch funnel; ops never nest, so a plain (non-reentrant) mutex is
	// correct.
	jmu &JrnGate = unsafe { nil }
	// [$journal:subscribe] cursors (§3.3; RULED: U1.13a — #762): per-sub
	// (stream, position); closing the journal terminates every
	// subscription (jrn_close leaves the records — a closed journal's
	// receive answers E_JOURNAL_CLOSED through jrn_get_open).
	subs        map[int]&JrnSubRecord
	next_sub_id int
	// declared_consistency is the handle floor (stream 7, L123 —
	// consistency_vocabulary.md): the `consistency` open/attach opts tokens,
	// validated ONCE at declaration against jrn_guarantee_advert. Empty =
	// undeclared (the pre-vocabulary behavior, byte-identical).
	declared_consistency []string
}

// JrnSubRecord — one local tail-follow subscription (§3.3): the consumer's
// per-stream cursor (entries strictly above `pos` deliver next).
@[heap]
struct JrnSubRecord {
mut:
	stream string
	pos    int
	closed bool
}

// StreamState is one named stream's chain state — the same shape as the flat
// `:default` fields on Journal. seq/head/chain are per-stream (§2.1.1).
@[heap]
struct StreamState {
pub mut:
	head_seq    int
mut:
	head_hash   string
	base_seq    int
	seam_anchor string
	// ecache — the same bounded window as the default stream (#1246).
	ecache &JrnEntryCache = unsafe { nil }
	// journal.md §3.2: the stream keeps only its newest entry (its kind,
	// chosen at its first append); kind_known once that was read
	keep_newest bool
	kind_known  bool
	// cx-platform-store#213 C1: the stream's alias key strings, joined once
	keys JrnKeys
}

// jrn_default_stream is the implicit stream when a caller names none. It is
// represented by the ABSENCE of a stream coordinate everywhere (no stream attr
// in the entry, no stream in the canonical bytes, the legacy alias path), so a
// journal that only ever uses it behaves byte-identically to the pre-stream
// module (the backward-compat invariant, §2.1.1).
const jrn_default_stream = ':default'

// jrn_all_streams is the stream SET source key (cx-platform-store#1 item 1;
// journal.md §3.3; RULED: STREAM-1): `[$journal:source $j :all]` reads every
// stream of the journal — the set grows with every new stream key — and is
// never a stream a writer may name.
const jrn_all_streams = ':all'

// jrn_stream_names answers the journal's non-empty streams in the ONE order
// every reader of the :all set uses — `:default` first, then the named
// streams by name — so a plain read and a live fold see the same rows.
fn jrn_stream_names(j &Journal) []string {
	mut names := []string{}
	jrn_named_all(j)
	for name, st in j.named {
		if st.head_seq > 0 {
			names << name
		}
	}
	names.sort()
	if j.head_seq > 0 {
		names.prepend(jrn_default_stream)
	}
	return names
}

// jrn_is_default reports whether a stream key denotes the invisible default.
fn jrn_is_default(stream string) bool {
	return stream == '' || stream == jrn_default_stream
}

// jrn_named_state returns (creating if absent) the named stream's mutable state.
// MUST NOT be called for the default stream (that uses the flat fields).
// After a lazy reopen a stream whose head read FAULTS on its first touch is
// not a stream the store holds no head of (cx-private#2037): the state handed
// back is genesis for this call only and the handle records none, so the
// next touch reads the head again instead of restarting the chain at seq 1.
pub fn jrn_named_state(mut j Journal, stream string) &StreamState {
	if st := jrn_named_peek(j, stream) {
		return st
	}
	if j.named_lazy && !jrn_is_default(stream) {
		st, found, f := jrn_load_named_try(mut j, stream)
		if found {
			return st
		}
		if _ := f {
			return &StreamState{
				head_hash:   jrn_genesis_prev
				seam_anchor: jrn_genesis_prev
				ecache:      &JrnEntryCache{}
			}
		}
	}
	st := &StreamState{
		head_hash:   jrn_genesis_prev
		seam_anchor: jrn_genesis_prev
		ecache:      &JrnEntryCache{}
	}
	jrn_named_put(mut j, stream, st)
	return st
}

// jrn_named_peek / jrn_named_put / jrn_seen_get / jrn_seen_put — the handle's
// two maps as an append reads and writes them. Appends hold the jmu SHARED
// (JrnGate), several at once on disjoint streams, so each lookup and each
// store is made under the gate's `smu`; a verb that holds the jmu whole is
// alone on the handle and may walk the maps as they are.
fn jrn_named_peek(j &Journal, stream string) ?&StreamState {
	if j.jmu == unsafe { nil } {
		return j.named[stream] or { return none }
	}
	mut mu := j.jmu.smu
	mu.@lock()
	st := j.named[stream] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	return st
}

fn jrn_named_put(mut j Journal, stream string, st &StreamState) {
	if j.jmu == unsafe { nil } {
		j.named[stream] = st
		return
	}
	mut mu := j.jmu.smu
	mu.@lock()
	if j.named_lazy && j.named_cap && stream !in j.named {
		// cx-private#2037 S2: a lazy handle keeps the streams it loaded per
		// stripe, oldest first, so it can let the oldest go (jrn_named_trim)
		i := jrn_stripe_of(stream)
		mut sp := j.jmu.stripes[i]
		if sp == unsafe { nil } {
			sp = &JrnStripe{}
			j.jmu.stripes[i] = sp
		}
		sp.loaded << stream
		stdatomic.add_u64(&g_jrn_named_loads, 1)
	}
	j.named[stream] = st
	mu.unlock()
}

// jrn_named_keep — how many loaded named streams a lazy handle keeps per
// stripe (cx-private#2037 DESIGN rev 5 S2): 8 x jrn_stripes = 8,192 streams.
// W2 touched ~500,000 aggregates of 10 M in 60 s, and each one a reopened
// handle loaded stayed in `named` and `head_seen` for the handle's life — the
// live set grew ~580 B an append and never fell. A stream let go is loaded
// again from its head alias on its next touch, as after the reopen.
const jrn_named_keep = 8

// jrn_named_cap_on — the cap's switch, CX_2037_JCAP (cx-private#2037 LEVERS
// P2X): on unless set to 0; read once by each journal open.
fn jrn_named_cap_on() bool {
	return os.getenv('CX_2037_JCAP') != '0'
}

// g_jrn_named_loads / g_jrn_named_drops — named streams a lazy handle loaded
// (a first touch since the open, or a touch after its state was let go) and
// let go (jrn_named_trim): the cap's miss count, read by the s2-census
__global g_jrn_named_loads = u64(0)
__global g_jrn_named_drops = u64(0)

// jrn_named_trim — a lazy handle lets go of the oldest streams the stripe it
// holds loaded beyond jrn_named_keep: their state and their head_seen entry.
// The caller holds the stripe's lock (no append of any of its streams is
// staging) and has swept its pend list; a stream whose append still waits for
// its flush (a pend not yet applied) is kept, and the trim stops there.
fn jrn_named_trim(mut j Journal, mut sp JrnStripe) {
	if !j.named_lazy || !j.named_cap || j.jmu == unsafe { nil } || sp.loaded.len <= jrn_named_keep {
		return
	}
	mut mu := j.jmu.smu
	mu.@lock()
	for sp.loaded.len > jrn_named_keep && j.named_lazy {
		name := sp.loaded[0]
		mut busy := false
		for p in sp.pend {
			if p != unsafe { nil } && p.stream == name {
				busy = true
				break
			}
		}
		if busy {
			break
		}
		sp.loaded.delete(0)
		stdatomic.add_u64(&g_jrn_named_drops, 1)
		j.named.delete(name)
		j.head_seen.delete(jrn_head_alias_s(j.tenant, name))
	}
	mu.unlock()
}

fn jrn_seen_get(j &Journal, alias string) string {
	if j.jmu == unsafe { nil } {
		return j.head_seen[alias]
	}
	mut mu := j.jmu.smu
	mu.@lock()
	v := j.head_seen[alias]
	mu.unlock()
	return v
}

fn jrn_seen_put(mut j Journal, alias string, v string) {
	if j.jmu == unsafe { nil } {
		j.head_seen[alias] = v
		return
	}
	mut mu := j.jmu.smu
	mu.@lock()
	j.head_seen[alias] = v
	mu.unlock()
}

// jrn_named_get answers a named stream's state, loading it from its head
// alias on its first touch after a lazy reopen (cx-private#2037 W2: the
// reopen loaded every stream of the tenant — 1.38 GB to open 1,000,000
// one-entry aggregates with no write). None for a stream the store holds no
// head of. A journal's ops are serialized by its jmu (#642), so the load
// writes the map under it.
fn jrn_named_get(j &Journal, stream string) ?&StreamState {
	if st := jrn_named_peek(j, stream) {
		return st
	}
	if !j.named_lazy || jrn_is_default(stream) {
		return none
	}
	unsafe {
		mut m := &Journal(j)
		return jrn_load_named_one(mut m, stream)
	}
}

// jrn_load_named_one loads one named stream's state as the eager reopen did
// (jrn_reload_named): its head from its head alias, its retained floor.
fn jrn_load_named_one(mut j Journal, name string) ?&StreamState {
	st, found, _ := jrn_load_named_try(mut j, name)
	if found {
		return st
	}
	return none
}

// jrn_get_meta_doc_locked is jrn_get_meta_doc_err under the store's op-lock
// (cx-private#2037 W2): a stream's first touch reads its head before the
// append takes the lock, and the handle's jmu is let go while an append waits
// for its group commit (cx-platform-store#17) — so the next writer on the
// handle met the commit leader holding the op-lock, and the guarded funnel's
// try-lock refused it E_STORE_HANDLE_RACE. Taken blocking and reentrant, as
// the append's own scope takes it.
fn jrn_get_meta_doc_locked(store_id int, alias string) (cx.Element, bool, ?cx.Node) {
	mut msh := store_lookup(store_id) or { return jrn_get_meta_doc_err(store_id, alias) }
	store_lock_enter(mut msh)
	d, found, f := jrn_get_meta_doc_err(store_id, alias)
	store_lock_exit(mut msh)
	return d, found, f
}

// jrn_load_named_try is jrn_load_named_one with the head read's fault kept
// apart from absence (found false, no fault): the eager reopen failed the
// open on that fault, and a writer must not take it for a new stream.
fn jrn_load_named_try(mut j Journal, name string) (&StreamState, bool, ?cx.Node) {
	return jrn_load_named_pre(mut j, name, JrnPreHead{})
}

// jrn_load_named_pre — the load, with the head a first touch read off the
// locks: when the head alias still names the doc that read decoded, its seq
// and hash are the head and the doc is not read here.
fn jrn_load_named_pre(mut j Journal, name string, pre JrnPreHead) (&StreamState, bool, ?cx.Node) {
	st, found, f := jrn_load_named_pre_alias(mut j, name, pre)
	if f != none {
		return st, found, f
	}
	// cx-platform-store#151 P3: a laned stream's head is its run directory's
	// (journal_run.v)
	st2, found2 := jrn_run_named_take(mut j, name, st, found)
	return st2, found2, none
}

fn jrn_load_named_pre_alias(mut j Journal, name string, pre JrnPreHead) (&StreamState, bool, ?cx.Node) {
	// cx-private#2037 W2: one take of the store's op-lock for the three reads
	// (the head alias, its doc's text, the stream's kind) — and the text is
	// parsed with the lock let go: the parse was a quarter of the load, under
	// a lock every append of the handle's store waits for
	alias := jrn_head_alias_s(j.tenant, name)
	mut msh := store_lookup(j.store_id) or { return jrn_load_named_try_plain(mut j, name) }
	store_lock_enter(mut msh)
	mut lt := ap_sub(msh, -1, 0)
	dhash, ok, af := jrn_store_get_alias_err(j.store_id, alias)
	lt = ap_sub(msh, 0, lt)
	mut text := ''
	mut tok := false
	mut tf := ?cx.Node(none)
	mut kd := cx.Element{}
	mut kfound := false
	mut alias_fault := false
	if _ := af {
		alias_fault = true
	}
	pre_hit := ok && !alias_fault && pre.ok && pre.dhash == dhash
	if ok && !alias_fault {
		if pre_hit {
			tok = true
		} else {
			text, tok, tf = jrn_store_get_doc_text_err(j.store_id, dhash)
		}
		lt = ap_sub(msh, 1, lt)
		if tok {
			kd, kfound, _ = jrn_get_meta_doc_err(j.store_id, jrn_keep_alias(j.tenant, name))
		}
		lt = ap_sub(msh, 2, lt)
	}
	store_lock_exit(mut msh)
	if f := af {
		return unsafe { nil }, false, f
	}
	if !ok {
		return unsafe { nil }, false, none
	}
	if f := tf {
		return unsafe { nil }, false, f
	}
	if !tok {
		return unsafe { nil }, false, none
	}
	mut shs := pre.seq
	mut shh := pre.hash
	if pre_hit {
		stdatomic.add_u64(&g_jrn_pre_heads, 1)
	} else {
		shd := jrn_parse_entry(text) or { return unsafe { nil }, false, none }
		shs = jrn_entry_attr(shd, 'seq').int()
		shh = jrn_entry_attr(shd, 'hash')
	}
	if shs < 1 || shh == '' {
		return unsafe { nil }, false, none
	}
	if msh.lock_depth > 0 && msh.lock_owner == code.cap_thread_id() {
		// P27X step 4's count: the state built with the store lock held
		stdatomic.add_u64(&g_ap_ul_states, 1)
	}
	mut st := &StreamState{
		head_seq:    shs
		head_hash:   shh
		base_seq:    0
		seam_anchor: jrn_genesis_prev
		ecache:      &JrnEntryCache{}
	}
	// the stream's kind, as jrn_keeps_newest reads it
	st.kind_known = true
	st.keep_newest = kfound && kd.attr('kind') == jrn_keep_newest_kind
	jrn_named_put(mut j, name, st)
	// the head doc this load read is the one the cache covers: the refresh
	// that follows reads the alias alone, not the doc and its parse again
	jrn_seen_put(mut j, alias, dhash + '|' + shh)
	if st.keep_newest {
		jrn_keep_floor(mut j, name)
	}
	ap_sub(msh, 3, lt)
	return st, true, none
}

// jrn_load_named_try_plain — the load on a handle whose store is not in the
// registry (no op-lock to take)
fn jrn_load_named_try_plain(mut j Journal, name string) (&StreamState, bool, ?cx.Node) {
	shd, found, sf := jrn_get_meta_doc_locked(j.store_id, jrn_head_alias_s(j.tenant, name))
	if f := sf {
		return unsafe { nil }, false, f
	}
	// cx-platform-store#151: a laned stream's head is its runs' (journal_run_read.v)
	shs, shh := jrun_head_over(j.store_id, j.tenant, name, if found {
		jrn_entry_attr(shd, 'seq').int()
	} else {
		0
	}, if found { jrn_entry_attr(shd, 'hash') } else { '' })
	if shs < 1 || shh == '' {
		return unsafe { nil }, false, none
	}
	st := &StreamState{
		head_seq:    shs
		head_hash:   shh
		base_seq:    0
		seam_anchor: jrn_genesis_prev
		ecache:      &JrnEntryCache{}
	}
	jrn_named_put(mut j, name, st)
	jrn_keep_floor(mut j, name)
	return st, true, none
}

// g_jrn_warm_reads — first touches whose head entry was read into the page
// cache with neither the handle's jmu nor the store's op-lock held;
// g_jrn_warm_in / g_jrn_warm_peak — the threads inside such a read now, and the
// most there were at once; g_jrn_warm_test_ns — a test's fixed length for the
// read (0: the read's own), so a test sees them overlap (cx-private#2037 W2);
// g_jrn_warm_test_slept — the ns those test reads really took, summed
// (https://github.com/cx-home/cx-platform-store/issues/205: under load a 20 ms
// sleep lasts longer, and the test's bound is a share of this sum, not of 20 ms)
__global g_jrn_warm_reads = u64(0)
__global g_jrn_warm_in = u64(0)
__global g_jrn_warm_peak = u64(0)
__global g_jrn_warm_test_ns = i64(0)
__global g_jrn_warm_test_slept = u64(0)

// jrn_first_touch_warm — a stream's first touch on a handle after a lazy
// reopen reads its head entry from the store's packs: on a store of many
// streams that is a read of the device (10 M aggregates, 64 writers: 44 % of
// the writers' on-CPU time, one writer at a time, under the handle's jmu AND
// the store's op-lock — cx-private#2037 W2, issuecomment-7314238432). Here the
// packs that may hold the entry are named under the op-lock (the head alias
// and the packs' membership filters: no index or entry byte), then BOTH locks
// are let go while the index blocks the lookup reads and the entry itself are
// read into the page cache through a descriptor of the read's own
// (cxstore.warm_pack_object), so the first touches of every writer on the
// handle wait on the device side by side. The head read that follows, under
// the locks as before, is the one that counts: this one decides nothing, and a
// stream another writer loaded meanwhile is found loaded. `held` is the
// handle's jmu, held by the caller; it is held again on return. Answers
// whether the jmu was let go (the caller reads the handle again).
// JrnPreHead — a stream's head as its first touch read it with no lock held
// (jrn_pre_head): the head alias's doc `dhash`, decoded from the entry object
// the touch read off the lock, and that entry's seq and hash. The doc is
// content-addressed, so the answer stands for any reader that finds the alias
// still naming `dhash`.
struct JrnPreHead {
mut:
	ok    bool
	dhash string
	seq   int
	hash  string
}

// JrnOneObject — a getter over the one object a first touch read
struct JrnOneObject {
	key []u8
	obj []u8
}

fn (o JrnOneObject) get(hash []u8) ?[]u8 {
	if hash == o.key {
		return o.obj
	}
	return none
}

// jrn_pre_head decodes a head entry from its object `obj` (verified against
// its address `key` by the read) exactly as the store's own read of doc
// `dhash` does — the graph's document, rendered canonical, parsed as an entry
// — with no lock held (cx-private#2037 W2: the decode, render and parse were
// ~70 us of an append under the store's op-lock). Not ok for a doc the store
// keeps another way (whole, as a document) or whose graph is more than the one
// object: the load under the lock reads it as before.
fn jrn_pre_head(ms &MemStore, dhash string, key []u8, obj []u8) JrnPreHead {
	if obj.len == 0 || dhash == '' || key.len == 0 || !store_objgraph_active(ms)
		|| ms.model == 'document' || store_whole_doc_root(dhash, key) {
		return JrnPreHead{}
	}
	doc := cxstore.load_document_from(JrnOneObject{ key: key, obj: obj }, key) or {
		return JrnPreHead{}
	}
	if doc.elements.len == 0 {
		return JrnPreHead{}
	}
	// P22X (CX_2037_LEANAPP=1): the seq and hash off the decoded element, no render and
	// re-parse (11.0 KB of an append's 62-81 in W2)
	seq, hash := if leanapp_on() {
		jrn_pre_head_lean(doc.elements[0])
	} else {
		jrn_pre_head_rendered(doc.elements[0])
	}
	if g_jrn_ph_verify && leanapp_on() {
		rseq, rhash := jrn_pre_head_rendered(doc.elements[0])
		stdatomic.add_u64(&g_jrn_ph_checked, 1)
		if rseq != seq || rhash != hash {
			stdatomic.add_u64(&g_jrn_ph_mismatch, 1)
		}
	}
	if seq < 1 || hash == '' {
		return JrnPreHead{}
	}
	return JrnPreHead{
		ok:    true
		dhash: dhash
		seq:   seq
		hash:  hash
	}
}

// g_jrn_pre_heads — stream loads that took their head from the first touch's
// read off the locks (tests read it)
__global g_jrn_pre_heads = u64(0)

fn jrn_first_touch_warm(mut j Journal, stream string, mut held JrnLock, mut pre JrnPreHead) bool {
	$if linux || macos {
		if !j.named_lazy {
			return false
		}
		// P22X: the first touch's allocation meter (tests; off unless set)
		ft0 := if g_jrn_ft_meter { gc_thread_allocated() } else { u64(0) }
		if _ := jrn_named_peek(j, stream) {
			return false
		}
		mut msh := store_lookup(j.store_id) or { return false }
		if msh.backend != 'cxpack' || msh.obj_pack == unsafe { nil } || msh.enc_key_id != ''
			|| store_remote_active(msh) {
			return false
		}
		alias := jrn_head_alias_s(j.tenant, stream)
		cold_count(&g_cold_touches)
		// under the op-lock, nothing that reads a record: whether the store's
		// cold stack may hold the stream's head at all (its filters), and the
		// stack itself, registered for a read off the lock
		mut st := unsafe { &ColdStack(nil) }
		mut hot := false
		mut cold_read := false
		// P7X S-B (CX_2037_ONETAKE): a store with a cold stack is read with no
		// take of its write lock — the reader is registered first, so the
		// stack it then finds is not closed under it (a stack is replaced
		// under the lock and closed after its free readers leave). Whether the
		// alias is hot or dropped is not asked here: the read under the lock
		// below and the load ask the store, and a stale cold answer is only a
		// head that does not match there (W2: 25,760 of 53,111 lock-wait
		// samples were this brief take)
		mut free_peek := false
		if jrn_onetake_on() && msh.col == unsafe { nil } && msh.cold != unsafe { nil }
			&& cold_free_read_enter() {
			st = msh.cold
			if st != unsafe { nil } {
				cold_read = true
				free_peek = true
			} else {
				cold_free_read_exit()
			}
		}
		if !cold_read {
			store_lock_enter(mut msh)
			st = msh.cold
			hot = alias in msh.aliases
			if !hot && st != unsafe { nil } && msh.col == unsafe { nil } && alias !in msh.cold_alias_dead {
				cold_read = cold_free_read_enter()
			}
			store_lock_exit(mut msh)
		}
		if !hot && !cold_read {
			// a stream the store holds no head of (or a close under way): the
			// append goes on under the jmu as before
			return false
		}
		held.unlock()
		if !hot && !st.alias_maybe(alias) {
			// the stack's filters rule the stream out (a probe of each kept
			// level's, off the lock too): a new stream, nothing to read
			cold_free_read_exit()
			if !free_peek {
				held.@lock()
				return true
			}
			// … or, unasked with no take, a stream whose head the store holds
			// above its stack (hot): the take below reads it from the store
			cold_read = false
		}
		stdatomic.add_u64(&g_jrn_warm_reads, 1)
		inside := stdatomic.add_u64(&g_jrn_warm_in, 1)
		if inside > stdatomic.load_u64(&g_jrn_warm_peak) {
			// a gauge for tests: two threads storing at once keep either's count
			stdatomic.store_u64(&g_jrn_warm_peak, inside)
		}
		mut cold_v := ''
		mut cold_root := []u8{}
		mut cold_blob := false
		mut cpre := ColdPre{}
		if cold_read {
			// the cold stack's own lookups — the head alias's record, then its
			// doc's — with no lock held: on a store of 10 M streams each is a
			// page of a mapped refs image the device has to bring (W2: ~500 of
			// 1,935 on-CPU samples in 3 s under both locks, the device busy
			// 37 % of the time). What they answer is read again under the
			// op-lock below; here only the pages matter.
			if dh := st.alias_value(alias) {
				cold_v = dh
				if r, b := st.doc_root_blob(dh) {
					cold_root = r.clone()
					cold_blob = b
				}
			}
			if store_ulmemo_on() || apphold_on() {
				// P7X C4 (and P27X step 3, CX_2037_APPHOLD): the stream's load
				// reads its keep alias under the lock (jrn_load_named_pre) —
				// asked here, off it
				cpre.st = st
				cpre.alias(jrn_keep_alias(j.tenant, stream))
			}
			cold_free_read_exit()
		}
		// the packs that may hold the entry, named under the op-lock by their
		// filters. What was read of the stack above is left with the store:
		// the lookups of this append under the lock — here, the head load, the
		// head refreshes, the head alias's put — answer from it instead of
		// walking the stack's levels again, six to ten times an append
		// (store_cold_memo_put)
		// P26X (CX_2037_PREANS): the held packs' guesses for the root the cold
		// read answered, made here on the pack set of generation G; the take
		// below only checks the root and G (cxstore.held_guesses_free)
		mut hgp := cxstore.HgPre{}
		if cold_root.len > 0 && preans_on() && msh.obj_pack != unsafe { nil } {
			mut opk := msh.obj_pack
			hgp = opk.held_guesses_free(cold_root)
		}
		store_lock_enter(mut msh)
		ap_begin(mut msh, 1)
		ap_mark(mut msh, 0)
		if cold_v != '' {
			store_cold_memo_put(mut msh, st, alias, cold_v, cold_root, cold_blob)
		}
		ap_mark(mut msh, 1)
		if cpre.st != unsafe { nil } {
			store_cold_pre_keep(mut msh, cpre)
		}
		ap_mark(mut msh, 2)
		mut key := []u8{}
		mut guesses := []cxstore.PackGuess{}
		mut dh_seen := ''
		if dh := store_alias(msh, alias) {
			if root := store_root(msh, dh) {
				dh_seen = dh
				if _ := msh.obj_sink.get(root) {
				} else {
					key = root.clone()
					ap_mark(mut msh, 3)
					if msh.obj_pack.hg_take(&hgp, root) {
						unsafe {
							guesses = hgp.guesses
						}
						if g_wl_stat {
							stdatomic.add_u64(&g_pa_hg_taken, 1)
						}
					} else {
						gs, asked := msh.obj_pack.held_guesses_n(root)
						unsafe {
							guesses = gs
						}
						if g_wl_stat {
							// P26X (CX_2037_PREANS): held packs' filters asked under the take
							stdatomic.add_u64(&g_pa_hg_ul, asked)
							if hgp.ok {
								stdatomic.add_u64(&g_pa_hg_stale, 1)
							}
						}
					}
					ap_mark(mut msh, 4)
				}
			}
		}
		store_lock_exit(mut msh)
		mut obj := []u8{}
		for g in guesses {
			if o := cxstore.warm_pack_object(g, key) {
				// P22X (CX_2037_LEANAPP=1): warm_pack_object's answer is already
				// this caller's own bytes (entry_payload of a buffer it read for
				// this call) — not copied again
				obj = if leanapp_on() { o } else { o.clone() }
				break
			}
		}
		if g_wl_stat && key.len > 0 {
			// P26X: first touches that asked the packs, and those the warm read found nothing for
			stdatomic.add_u64(&g_pa_hg_calls, 1)
			if obj.len == 0 {
				stdatomic.add_u64(&g_pa_hg_miss, 1)
			}
		}
		if g_jrn_warm_test_ns > 0 {
			s0 := time.sys_mono_now()
			time.sleep(g_jrn_warm_test_ns)
			slept := time.sys_mono_now() - s0
			stdatomic.add_u64(&g_jrn_warm_test_slept, int(if slept > 2_000_000_000 {
				u64(2_000_000_000)
			} else {
				slept
			}))
		}
		// the head itself, decoded here from the object just read: the load
		// under the lock then reads the alias alone
		ph0 := if g_jrn_ft_meter { gc_thread_allocated() } else { u64(0) }
		ph := jrn_pre_head(msh, dh_seen, key, obj)
		if g_jrn_ft_meter && ph.ok {
			jrn_ft_meter_add(&g_jrn_ph_bytes, &g_jrn_ph_n, ph0)
		}
		pre.ok = ph.ok
		pre.dhash = ph.dhash
		pre.seq = ph.seq
		pre.hash = ph.hash
		stdatomic.sub_u64(&g_jrn_warm_in, 1)
		held.@lock()
		if obj.len > 0 && !pre.ok {
			// the entry's object, read and verified against its address with no
			// lock held, is kept as a read of the pack keeps it (the page cache
			// of paged-in objects) — when the stream's head still names it: the
			// head read under the locks then touches no pack at all, neither its
			// index block nor its entry (W2: both were pages of the pack's
			// mapping, resident from then on — 2.5-3.2 GB of them at the peak)
			store_lock_enter(mut msh)
			if dh := store_alias(msh, alias) {
				if root := store_root(msh, dh) {
					if root == key {
						store_page_cache_put(mut msh, store_cache_key_own(key), obj)
					}
				}
			}
			store_lock_exit(mut msh)
		}
		if g_jrn_ft_meter && pre.ok {
			jrn_ft_meter_add(&g_jrn_ft_bytes, &g_jrn_ft_n, ft0)
		}
		return true
	}
	return false
}

// JrnPend — one append's head advance, owed to its handle (Journal.pend).
// `state` is written by the append's own thread once its group commit has
// answered (1: durable, 2: the flush failed) and read under the handle's jmu.
@[heap]
struct JrnPend {
	stream string
	is_def bool
	seq    int
	hash   string
	dhash  string
mut:
	state u64
}

// JmuHold — the handle's jmu as the dispatch funnel holds it for an op: an
// append lets it go while it waits for its group commit and does not take it
// again (`let_go`), so the funnel releases only a jmu it still holds.
struct JmuHold {
mut:
	// the jmu, and how the funnel holds it: whole (`gate` alone), or shared
	// with the stream's lock `mu` of `stripe` (an append, cx-private#2037)
	gate   &JrnGate   = unsafe { nil }
	stripe &JrnStripe = unsafe { nil }
	mu     &JrnLock   = unsafe { nil }
	let_go bool
	// the caller reads the answer's attributes alone (audit:emit's seq and hash): the run lane
	// hands its entry back without the event beside it (cx-platform-store#213)
	bare bool
	// the payload doc's prep, made by the funnel BEFORE it took the jmu
	// (cx-private#2037 W1): the render and hash of the event depend on the
	// event alone, and were a sixth of the work every append did under the jmu
	pay_ok   bool
	pay_prep PutPrep
	// https://github.com/cx-home/cx-platform-connector/issues/55 P2: for an append the run
	// lane takes, the lane's own payload (its canonical bytes and address, one pass of the
	// direct writer) instead of the classic payload doc's render, parse and hash, which the
	// lane never reads
	run_pre JrnRunPre
}

// JrnRunPre — a laned append's payload made by the funnel before the jmu (jrn_run_payload)
struct JrnRunPre {
	ok    bool
	canon string
	addr  string
}

// g_jrn_pre_preps — appends whose payload doc was rendered and hashed by the
// funnel before it took the handle's jmu (tests read it, cx-private#2037 W1)
__global g_jrn_pre_preps = u64(0)

// g_jrn_all_prep_b — bytes reserved for append-all's document preps (a test's counter;
// https://github.com/cx-home/v/issues/125 V10: none for a batch the run lane takes)
__global g_jrn_all_prep_b = u64(0)

// g_jrn_jmu_takes — how many times a handle's jmu was taken by the dispatch
// funnels and by an append's own thread after its group commit (tests read
// it: one take an append, cx-private#2037 W1)
__global g_jrn_jmu_takes = u64(0)

// g_jrn_stream_takes — appends that took their handle's jmu shared and their
// stream's lock (tests read it, cx-private#2037)
__global g_jrn_stream_takes = u64(0)

// jrn_pend_sweep — under the handle's jmu: advance the in-process head for
// every append of this handle whose group commit has answered, forward only
// (a later append may have advanced the stream past it), and forget the ones
// whose flush failed. An append still waiting stays. Every op on the handle
// runs this as it takes the jmu, so an op sees every head a returned append
// advanced — the append's thread set its state before it returned.
fn jrn_pend_sweep(mut j Journal) {
	jrn_pend_sweep_list(mut j, mut j.pend)
	if j.jmu == unsafe { nil } {
		return
	}
	// the jmu is held whole: no append holds a stream's lock
	for i in 0 .. j.jmu.stripes.len {
		mut sp := j.jmu.stripes[i]
		if sp != unsafe { nil } && sp.pend.len > 0 {
			jrn_pend_sweep_list(mut j, mut sp.pend)
		}
	}
}

// jrn_pend_count — the head advances the handle's appends still owe it
// (under the jmu held whole; tests read it)
fn jrn_pend_count(j &Journal) int {
	mut n := j.pend.len
	if j.jmu != unsafe { nil } {
		for sp in j.jmu.stripes {
			if sp != unsafe { nil } {
				n += sp.pend.len
			}
		}
	}
	return n
}

// jrn_pend_sweep_list — the sweep over one list: the handle's own (under the
// jmu held whole) or a stream lock's (under that lock, or the jmu whole).
fn jrn_pend_sweep_list(mut j Journal, mut pend []&JrnPend) {
	if pend.len == 0 {
		return
	}
	mut w := 0
	for i in 0 .. pend.len {
		mut p := pend[i]
		st8 := stdatomic.load_u64(&p.state)
		if st8 == 0 {
			pend[w] = p
			w++
			continue
		}
		if st8 != 1 {
			continue
		}
		if p.is_def {
			if p.seq > j.head_seq {
				j.head_seq = p.seq
				j.head_hash = p.hash
				// the head alias names this entry's doc: the cache covers it
				jrn_seen_put(mut j, jrn_head_alias_s(j.tenant, p.stream), p.dhash + '|' + p.hash)
			}
		} else {
			mut st := jrn_named_state(mut j, p.stream)
			if p.seq > st.head_seq {
				st.head_seq = p.seq
				st.head_hash = p.hash
				jrn_seen_put(mut j, jrn_head_alias_s(j.tenant, p.stream), p.dhash + '|' + p.hash)
			}
		}
	}
	for i in w .. pend.len {
		pend[i] = unsafe { nil }
	}
	pend.trim(w)
}

// jrn_env_verb — the journal verbs the env-aware funnel carries. Every other
// journal verb falls through it to journal_stdlib_builtin, and must not take
// the handle's jmu on the way: an append took it twice, once here to learn
// that this funnel has no arm for it (cx-private#2037 W1, W=64: 8 % of the 64
// writers' time waiting for that first take).
fn jrn_env_verb(name string) bool {
	return name in ['journal-subscribe', 'journal-fold', 'journal-txn', 'journal-fold-slice',
		'journal-fold-value', 'journal-replay', 'journal-dry-run', 'journal-snapshot',
		'journal-resnapshot', 'journal-fold-from', 'journal-coherence', 'journal-upcast',
		'journal-apply-erasures', 'journal-replicate', 'journal-erase-subject']
}

// jrn_named_fault — after a lazy reopen, the fault the head read of a stream
// not yet touched answers (none when it loads, or the store holds no head of it)
fn jrn_named_fault(mut j Journal, stream string) ?cx.Node {
	return jrn_named_fault_pre(mut j, stream, JrnPreHead{})
}

// jrn_named_fault_pre — jrn_named_fault with the head the first touch read
// off the locks (JrnPreHead; not ok: none was read)
fn jrn_named_fault_pre(mut j Journal, stream string, pre JrnPreHead) ?cx.Node {
	if !j.named_lazy || jrn_is_default(stream) {
		return none
	}
	if _ := jrn_named_peek(j, stream) {
		return none
	}
	_, _, f := jrn_load_named_pre(mut j, stream, pre)
	return f
}

// jrn_named_all loads every named stream of a lazy reopen before a walk of
// them all (the stream list, coherence, rotate, snapshots, erasure), in the
// eager reopen's order; a stream already touched keeps the state it holds.
// A fault reading the streams leaves the handle lazy, as it was.
fn jrn_named_all(j &Journal) {
	if !j.named_lazy {
		return
	}
	unsafe {
		mut m := &Journal(j)
		touched := m.named.clone()
		m.named = map[string]&StreamState{}
		if _ := jrn_reload_named(mut m) {
			m.named = touched
			return
		}
		for name, st in touched {
			m.named[name] = st
		}
		m.named_lazy = false
	}
}

@[heap]
struct JournalRegistry {
mut:
	journals map[int]&Journal
	next_id  int
}

__global (
	g_journal_reg voidptr
)

fn journal_reg() &JournalRegistry {
	if g_journal_reg == unsafe { nil } {
		r := &JournalRegistry{
			journals: map[int]&Journal{}
		}
		g_journal_reg = voidptr(r)
	}
	return unsafe { &JournalRegistry(g_journal_reg) }
}

// g_journal_reg_lock guards the registry map (#642: pump threads look
// journals up concurrently with registration — same posture as
// g_store_reg_lock).
const g_journal_reg_lock = &sync.Mutex(sync.new_mutex())

fn journal_register(j &Journal) int {
	// cx-platform-store#181 step 2: the store holds a journal (its payload documents' deletes
	// keep an erasure count)
	jrun_mark_journal(j.store_id)
	mut l := unsafe { g_journal_reg_lock }
	l.@lock()
	mut reg := journal_reg()
	reg.next_id++
	id := reg.next_id
	reg.journals[id] = j
	l.unlock()
	return id
}

// journal_release lets a closed handle go (cx-platform-store#87): a store
// daemon attaches a read-only journal for every read request it serves and
// closes it when the answer is built, and a registry that kept each one — with
// the entry texts its read cached — grew the daemon by every page a reader
// read. Ids are never reused (next_id only rises), so an id at or below
// next_id that the map no longer holds is one a close released: journal_issued
// tells it from an id nothing issued, and it still answers closed.
fn journal_release(id int) {
	mut l := unsafe { g_journal_reg_lock }
	l.@lock()
	mut reg := journal_reg()
	// cx-platform-store#191: the slot is cleared before the delete (which leaves the value
	// word in the map's dense array), so the released journal is garbage
	if id in reg.journals {
		reg.journals[id] = unsafe { nil }
		reg.journals.delete(id)
	}
	l.unlock()
}

// journal_issued — `id` was answered by an open or an attach of this process
// (held, or released by its close)
fn journal_issued(id int) bool {
	mut l := unsafe { g_journal_reg_lock }
	l.@lock()
	reg := journal_reg()
	ok := id >= 1 && id <= reg.next_id
	l.unlock()
	return ok
}

// journal_registry_len — the handles the registry holds (the #87 tests' bound)
fn journal_registry_len() int {
	mut l := unsafe { g_journal_reg_lock }
	l.@lock()
	n := journal_reg().journals.len
	l.unlock()
	return n
}

fn journal_lookup(id int) ?&Journal {
	mut l := unsafe { g_journal_reg_lock }
	l.@lock()
	reg := journal_reg()
	r := reg.journals[id] or {
		l.unlock()
		return none
	}
	l.unlock()
	return r
}

// ── value helpers ───────────────────────────────────────────────────────

pub fn jrn_str(s string) cx.Node {
	return cx.mk_string(s)
}

pub fn jrn_int(i i64) cx.Node {
	return cx.mk_int(i)
}

pub fn jrn_null() cx.Node {
	return cx.mk_null()
}

// jrn_empty is the absence channel: the empty node-set (`code.md` §9.1.2).
// An out-of-range / empty read is "nothing here" — absence, NOT null.
pub fn jrn_empty() cx.Node {
	return cx.mk_element(cx.Element{
		name:  code.seq_marker_name
		items: []
	})
}

pub fn jrn_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  code.seq_marker_name
		items: items
	})
}

pub fn jrn_arg_str(n cx.Node) ?string {
	if n.is_string() {
		return n.string_value()
	}
	code.note_operand_fault('journal', 'journal-', 'string', n)
	return none
}

fn jrn_arg_int(n cx.Node) ?int {
	if n.is_int() {
		return int(n.int_value())
	}
	code.note_operand_fault('journal', 'journal-', 'int', n)
	return none
}

// jrn_map_get reads a string-valued key from a `{k: v}` map value (its
// MapEntry list), with an attribute-form fallback for handle/opts elements
// rendered as attrs and the unevaluated `[map …]` literal. Returns none when
// absent.
pub fn jrn_map_get(m cx.Node, key string) ?string {
	if m.is_map_node() {
		for e in m.map_entries() {
			if e.key_image_is(key) {
				if e.is_decl() {
					return ''
				}
				if e.value.is_scalar_node() {
					return cx.scalar_value_str_public(e.value.scalar_value())
				}
				return ''
			}
		}
		return none
	}
	if m.is_element() {
		me := m.element()
		if me.name == 'map' {
			for it in me.items {
				if it.is_element() && it.element().name == key {
					ite := it.element()
					if ite.items.len > 0 {
						v := ite.items[0]
						if v.is_scalar_node() {
							return cx.scalar_value_str_public(v.scalar_value())
						}
						return ''
					}
					return ''
				}
			}
		}
		for a in me.attrs {
			if a.name == key {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return none
}

// jrn_map_get_seq reads a sequence-valued opts key as its items' scalar
// strings (a single scalar value reads as a one-item list).
fn jrn_map_get_seq(m cx.Node, key string) ?[]string {
	if m.is_map_node() {
		for e in m.map_entries() {
			if e.key_image_is(key) {
				if e.is_decl() {
					return none
				}
				return jrn_seq_strings([e.value])
			}
		}
		return none
	}
	if m.is_element() {
		for it in m.element().items {
			if it.is_element() && it.element().name == key {
				return jrn_seq_strings(it.element().items)
			}
		}
	}
	return none
}

// jrn_seq_strings flattens an opts value position to its scalar strings: a
// sequence child contributes its items, a bare string contributes itself.
fn jrn_seq_strings(vals []cx.Node) ?[]string {
	mut out := []string{}
	for v in vals {
		if v.is_element() && (v.element().name == code.seq_marker_name
			|| v.element().name == '') {
			for s in v.element().items {
				if s.is_string() {
					out << s.string_value()
				}
			}
		} else if v.is_string() {
			out << v.string_value()
		}
	}
	if out.len > 0 {
		return out
	}
	return none
}

fn jrn_map_get_int(m cx.Node, key string) ?int {
	s := jrn_map_get(m, key) or { return none }
	return s.int()
}

fn jrn_map_has(m cx.Node, key string) bool {
	if _ := jrn_map_get(m, key) {
		return true
	}
	return false
}

// jrn_handle_of reads the integer journal handle off a `[journal handle=N …]`.
fn jrn_handle_of(n cx.Node) ?int {
	// the head name first: element() of a shaped record list builds its records as maps
	// (cx-platform-store#30), and a journal handle is never one
	if n.is_element() && n.element_head().name == 'journal' {
		for a in n.element().attrs {
			if a.name == 'handle' {
				return cx.scalar_value_str_public(a.value).int()
			}
		}
	}
	return none
}

// jrn_get_open resolves a journal argument to its live Journal. On a closed
// handle → CXER4612; on a bad handle → CXER4610.
pub fn jrn_get_open(arg cx.Node) (&Journal, cx.Node, bool) {
	id := jrn_handle_of(arg) or {
		return unsafe { nil }, mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: expected a [journal] handle'), false
	}
	j := journal_lookup(id) or {
		if journal_issued(id) {
			// a close released it (journal_release)
			return unsafe { nil }, mk_err(jrn_err_closed,
				'E_JOURNAL_CLOSED: operation on a closed journal'), false
		}
		return unsafe { nil }, mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: unknown journal handle ${id}'), false
	}
	if !j.is_open {
		return unsafe { nil }, mk_err(jrn_err_closed, 'E_JOURNAL_CLOSED: operation on a closed journal'), false
	}
	return j, jrn_null(), true
}

// jrn_guarantee_advert is the guarantee set THIS journal surface advertises
// (stream 7, L123 — journal.md §4.4): the §4.4 committed-prefix contract,
// the replay/snapshot/fold-from position pins, the §3.7 signed head-set,
// forward-only head refresh, and gapless-under-the-read-guard.
// `read-your-writes` is advertised only over a local backing store (mem://,
// file://) — a byte-source remote cannot prove its own writes visible back
// through a caching layer; the store-advert refinement is stream-7 W4's.
fn jrn_guarantee_advert(store_id int) []string {
	mut adv := ['prefix-consistent', 'at-seq-pinned', 'at-head-set', 'monotonic-reads', 'gapless']
	if ms := store_lookup(store_id) {
		// Local backings: mem + every local-filesystem model (the subtree
		// default resolves a bare file:// to cxpack; document+file:// to
		// file; object-per-key to cxobj — all one local mount). A
		// remote-active or byte-source backing (s3, http) never advertises
		// read-your-writes.
		if ms.backend in ['mem', 'file', 'cxobj', 'cxpack'] && !store_remote_active(ms) {
			adv << 'read-your-writes'
		}
	}
	return adv
}

// jrn_floor_declared reports whether the handle's declared consistency floor
// carries a token.
fn jrn_floor_declared(j &Journal, token string) bool {
	return token in j.declared_consistency
}

// jrn_handle_element builds the opaque `[journal …]` handle value.
fn jrn_handle_element(id int, j &Journal) cx.Node {
	mut e := cx.Element{
		name:  'journal'
		attrs: [
			cx.Attribute{
				name:  'handle'
				value: cx.sv_of(i64(id))
			},
			cx.Attribute{
				name:  'tenant'
				value: cx.sv_of(j.tenant)
			},
			cx.Attribute{
				name:  'state'
				value: cx.sv_string(if j.is_open { 'open' } else { 'closed' })
			},
			cx.Attribute{
				name:  'head-seq'
				value: cx.sv_of(i64(j.head_seq))
			},
			cx.Attribute{
				name:  'head-hash'
				value: cx.sv_of(j.head_hash)
			},
			cx.Attribute{
				name:  'hash-algo'
				value: cx.sv_of(j.hash_algo)
			},
			cx.Attribute{
				name:  'read-only'
				value: cx.sv_of(j.read_only)
			},
			cx.Attribute{
				name:  'on-close'
				value: cx.sv_of('journal/close')
			},
		]
	}
	// Stream 7 (L123): the declared floor is inspectable on the handle —
	// inspection answers VALUES; only declarations refuse. Undeclared
	// handles carry no attribute (byte-identical to the pre-vocabulary
	// handle).
	if j.declared_consistency.len > 0 {
		mut toks := []string{}
		for t in j.declared_consistency {
			toks << ':${t}'
		}
		e.attrs << cx.Attribute{
			name:  'consistency'
			value: cx.sv_of(toks.join(' '))
		}
	}
	return cx.mk_element(e)
}

// ── store-partition keys ──────────────────────────────────────────────────
//
// Entries are persisted as docs in the underlying store; aliases give a stable
// per-tenant namespace so an open re-reads the chain head + entry index. A
// store doc is content-addressed by hash, so the alias `entry/<tenant>/<seq>`
// → doc-hash is the seq→doc index, and `head/<tenant>` carries `seq:hash`.

fn jrn_entry_alias(tenant string, seq int) string {
	c1_join()
	return 'cx-journal/entry/${tenant}/${seq}'
}

fn jrn_head_alias(tenant string) string {
	c1_join()
	return 'cx-journal/head/${tenant}'
}

// Stream-aware alias variants (§2.1.1). The default stream uses the legacy paths
// above (no stream segment) so its on-store layout is byte-identical; a named
// stream gets a disjoint `/s/<stream>/` sub-namespace within the same tenant.
fn jrn_entry_alias_s(tenant string, stream string, seq int) string {
	if jrn_is_default(stream) {
		return jrn_entry_alias(tenant, seq)
	}
	c1_join()
	return 'cx-journal/entry/${tenant}/s/${stream}/${seq}'
}

// jrn_head_alias_in — jrn_head_alias_s for a named stream written into the caller's buffer, for
// the alias LOOKUP only (the leanapp read: no node is made of it); the default stream's, a name
// too long for the buffer, or a store read through the builtin take jrn_head_alias_s's own string
@[inline]
fn jrn_head_alias_in(mut ab [224]u8, tenant string, stream string) string {
	pre := 'cx-journal/head/'
	mid := '/s/'
	n := pre.len + tenant.len + mid.len + stream.len
	if jrn_is_default(stream) || n > ab.len || !leanapp_on() {
		return jrn_head_alias_s(tenant, stream)
	}
	unsafe {
		mut k := 0
		vmemcpy(&ab[k], pre.str, pre.len)
		k += pre.len
		vmemcpy(&ab[k], tenant.str, tenant.len)
		k += tenant.len
		vmemcpy(&ab[k], mid.str, mid.len)
		k += mid.len
		vmemcpy(&ab[k], stream.str, stream.len)
		return tos(&ab[0], n)
	}
}

fn jrn_head_alias_s(tenant string, stream string) string {
	if jrn_is_default(stream) {
		return jrn_head_alias(tenant)
	}
	c1_join()
	return 'cx-journal/head/${tenant}/s/${stream}'
}

// jrn_state_entry_node_of resolves one named-stream entry at absolute seq
// through its store alias (#1246: the store IS the entry text — the handle
// keeps none), hydrated for the read surface. This is also the #628 path: a
// sibling handle's appends on a shared root land in the store, so reads see
// the live tail rather than only what this handle wrote.
fn jrn_state_entry_node_of(j &Journal, stream string, st &StreamState, seq int) ?cx.Node {
	// cx-private#2106: an entry outside the bounded window is read as its node
	if seq > st.base_seq && !jrn_ecache_has(st.ecache, seq) {
		if n := jrn_store_entry_node_local(j.store_id, j.tenant, stream, seq) {
			return jrn_hydrate_entry(j.store_id, n)
		}
	}
	text := jrn_state_entry_text(j, stream, st, seq) or { return none }
	e := jrn_parse_entry(text) or { return none }
	return jrn_hydrate_entry(j.store_id, cx.mk_element(e))
}

// jrn_state_collect_range_of collects a named stream's entries in [from,to]
// (seq), each resolved from the store.
pub fn jrn_state_collect_range_of(j &Journal, stream string, st &StreamState, from int, to int) []cx.Node {
	mut items := []cx.Node{}
	mut lo := from
	if lo < st.base_seq + 1 {
		lo = st.base_seq + 1
	}
	mut hi := to
	if hi > st.head_seq {
		hi = st.head_seq
	}
	for s in lo .. hi + 1 {
		if node := jrn_state_entry_node_of(j, stream, st, s) {
			items << node
		}
	}
	return items
}

// jrn_stream_base is one stream's retained floor: the seq BEFORE the first
// retained entry (0 on an unpruned chain; the compaction boundary B on a
// segment — §4.10). The stream-7 read guards key off it.
pub fn jrn_stream_base(j &Journal, stream string) int {
	if jrn_is_default(stream) {
		return j.base_seq
	}
	if st := jrn_named_get(j, stream) {
		return st.base_seq
	}
	return 0
}

// jrn_refresh_head re-reads the DURABLE head of one stream into this
// instance's cache (#628): writable opens of one root share the live store,
// so a sibling handle's appends advance the durable head past this handle's
// cache. Forward-only (a durable head can never legitimately be behind the
// cache this instance just advanced under the commit lock).
//
// A durable read that FAILED — the head alias read or the head doc's read
// refused (a capability denial on a served store, CXER0271) or erroring — is
// ANSWERED by jrn_refresh_head_err: the err node comes back and the cache is
// left as it was. Before it the failure returned silently and every read verb
// built on the refresh (source, head, head-fresh, since, slice) answered EMPTY
// — a refused read read as a stream that never committed
// (cx-platform-connector#56: sync status cursor='' seq=0; #57: connector
// readout calls=0). Absence (no alias yet) stays absence: none. A READ verb
// calls jrn_refresh_head_err and answers the failure; jrn_refresh_head (the
// failure dropped) stays for the write / group / ingest paths, which hold
// their own answer to a failed durable read. A GROUP handle's readers keep
// dropping it (the group path reads its heads over the store wire, where a
// local alias read is not served — cx-platform-store#149's jrn_group_head
// takes the local answer as it was): `j.group == ''` guards each reader.
pub fn jrn_refresh_head(mut j Journal, stream string) {
	jrn_refresh_head_err(mut j, stream) or { return }
}

pub fn jrn_refresh_head_err(mut j Journal, stream string) ?cx.Node {
	if jrn_pinned(j, stream) {
		return none
	}
	c1_refresh()
	// cx-private#2037: under the store's op-lock, taken blocking and reentrant
	// (as jrn_get_meta_doc_locked takes it) — appends to disjoint streams stage
	// side by side now, and a head read through the guarded funnel's try-lock
	// met another append's stage and answered nothing
	mut msh := store_lookup(j.store_id) or { return jrn_refresh_head_in(mut j, stream) }
	store_lock_enter(mut msh)
	f := jrn_refresh_head_in(mut j, stream)
	store_lock_exit(mut msh)
	return f
}

fn jrn_refresh_head_in(mut j Journal, stream string) ?cx.Node {
	if !jrn_is_default(stream) {
		jrn_named_state(mut j, stream)
	}
	// cx-platform-store#151 P3: a laned stream's head is its run directory's
	// (journal_run.v); the alias below raises it only past that
	if msh := store_lookup(j.store_id) {
		jrn_run_head_take(mut j, msh, stream)
	}
	// #784 S0: the alias first (an in-memory lookup); the doc is read and
	// parsed only when it names a head this cache has not covered yet.
	// connector#55 P2 step 2: a laned stream's alias is absent (a laned commit
	// writes none), so the name is built for the lookup in a buffer of this
	// frame (no allocation) and on the heap only when the alias is there
	mut ab := [224]u8{}
	look := jrn_head_alias_in(mut ab, j.tenant, stream)
	dhash, ok, af := jrn_store_get_alias_err(j.store_id, look)
	if fa := af {
		return fa
	}
	if !ok || dhash == '' {
		return none
	}
	c1 := c1_on()
	mut ks := &JrnKeys(unsafe { nil })
	if c1 {
		ks = jrn_keys(mut j, stream)
	}
	alias := if c1 { ks.halias } else { jrn_head_alias_s(j.tenant, stream) }
	// skip only while the cache still holds the head it held when it covered
	// this doc (any other path that moves the cache — reload, ingest, a seam —
	// makes the next refresh read again)
	cached := if jrn_is_default(stream) { j.head_hash } else { jrn_named_state(mut j, stream).head_hash }
	if c1 {
		// cx-platform-store#213 C1: the pair a laned commit kept on the stream (jrn_run_seen_put),
		// then the memo's `<doc>|<head>` read in place, not joined to compare
		if jrn_keys_seen_is(j, ks, dhash, cached) || jrn_seen_is(j, alias, dhash, cached) {
			return none
		}
	} else {
		c1_join()
		if jrn_seen_get(j, alias) == dhash + '|' + cached {
			return none
		}
	}
	text, tok, tf := jrn_store_get_doc_text_err(j.store_id, dhash)
	if ft := tf {
		return ft
	}
	if !tok {
		return none
	}
	hd := jrn_parse_entry(text) or { return none }
	hs := jrn_entry_attr(hd, 'seq').int()
	hh := jrn_entry_attr(hd, 'hash')
	if hh == '' {
		return none
	}
	if jrn_is_default(stream) {
		if hs > j.head_seq {
			j.head_seq = hs
			j.head_hash = hh
		}
	} else {
		mut st := jrn_named_state(mut j, stream)
		if hs > st.head_seq {
			st.head_seq = hs
			st.head_hash = hh
		}
	}
	if !jrn_is_default(stream) {
		jrn_keep_floor(mut j, stream)
	}
	now := if jrn_is_default(stream) { j.head_hash } else { jrn_named_state(mut j, stream).head_hash }
	jrn_seen_put(mut j, alias, dhash + '|' + now)
	return none
}

// jrn_pinned — whether `stream` is the one this handle keeps its cached head of
fn jrn_pinned(j &Journal, stream string) bool {
	return j.pin_on && (j.pin == stream || (jrn_is_default(j.pin) && jrn_is_default(stream)))
}

// jrn_cached_head — this handle's cached head of `stream` (seq, hash)
fn jrn_cached_head(mut j Journal, stream string) (int, string) {
	if jrn_is_default(stream) {
		return j.head_seq, j.head_hash
	}
	st := jrn_named_state(mut j, stream)
	return st.head_seq, st.head_hash
}

// jrn_set_cached_head sets this handle's cached head of `stream`, either way
fn jrn_set_cached_head(mut j Journal, stream string, seq int, hash string) {
	if jrn_is_default(stream) {
		j.head_seq = seq
		j.head_hash = hash
	} else {
		mut st := jrn_named_state(mut j, stream)
		st.head_seq = seq
		st.head_hash = hash
	}
}

// jrn_durable_head — the stream's head as its head alias names it (seq,
// hash; 0 and '' when it has none)
fn jrn_durable_head(j &Journal, stream string) (int, string) {
	dhash, ok, af := jrn_store_get_alias_err(j.store_id, jrn_head_alias_s(j.tenant, stream))
	if _ := af {
		return 0, ''
	}
	// cx-platform-store#151: a laned head is its runs' (journal_run_read.v)
	if !ok || dhash == '' {
		return jrun_head(j.store_id, j.tenant, stream)
	}
	text, tok, tf := jrn_store_get_doc_text_err(j.store_id, dhash)
	if _ := tf {
		return 0, ''
	}
	if !tok {
		return jrun_head(j.store_id, j.tenant, stream)
	}
	hd := jrn_parse_entry(text) or { return jrun_head(j.store_id, j.tenant, stream) }
	return jrun_head_over(j.store_id, j.tenant, stream, jrn_entry_attr(hd, 'seq').int(),
		jrn_entry_attr(hd, 'hash'))
}

fn jrn_algo_alias(tenant string) string {
	return 'cx-journal/algo/${tenant}'
}

// ── canonical entry hashing (composes hash via cx_text_hash) ──────────────
//
// The entry hash is computed over the canonical CX bytes of the chain-relevant
// fields (seq + tenant + actor + authority + ts + prev-hash + the [event]
// payload), via the same Layer-1 text hash the store + `cx hash` CLI use.
// hash-algo selects sha256/384/512/blake3; cx_text_hash is sha256 (the §4.2
// default + the only digest needed for the conformance tier). The algo tag
// prefixes the hex so `verify` is unambiguous and the genesis sentinel is
// distinguishable from a real digest.

// I1 row 11 (#720 / erasure L184, audit C1): the entry-canonical preimage
// carries the payload's own Tier-1 tagged ADDRESS as an envelope field —
// the payload body child is gone (ONE entry form, no dual-accept). The
// chain covers the address, which is intact after a lawful shred, so
// verify's three checks pass with payloads destroyed — exactly the
// mandate. Wrapper element, field order, and the non-default-only
// `stream` binding are unchanged (the journal.md-normative form).
fn jrn_canonical_bytes(seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, payload_addr string) string {
	return render_canonical(jrn_canonical_node(seq, tenant, stream, actor, authority, ts,
		prev_hash, payload_addr))
}

// jrn_seq_attr — the `seq` attribute as the data reader types `seq=1`: an
// integer with its type inline (cx-core-data#74: a record built so reads back
// as itself, so its address and its object graph take the node lane)
fn jrn_seq_attr(seq int) cx.Attribute {
	return cx.Attribute{
		name:      'seq'
		value:     cx.sv_of(i64(seq))
		has_dtype: true
		dtype:     .int_type
	}
}

// jrn_canonical_node — the entry-canonical record jrn_canonical_bytes renders
// (cx-core-data#74: the default algorithm's chain hash takes it through the
// node lane, jrn_chain_hash, without parsing its own rendering).
fn jrn_canonical_node(seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, payload_addr string) cx.Node {
	mut attrs := [jrn_seq_attr(seq), cx.Attribute{
		name:  'tenant'
		value: cx.sv_of(tenant)
	}]
	// `stream` is bound into the hash for NON-default streams only (§2.1.1): a
	// default-stream entry omits it, so its canonical bytes — and thus its hash —
	// are byte-identical to the pre-stream module. Binding `stream` for named
	// streams makes relabeling an entry across streams a detectable tamper (§4.2).
	if !jrn_is_default(stream) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'actor'
		value: cx.sv_of(actor)
	}
	attrs << cx.Attribute{
		name:  'authority'
		value: cx.sv_of(authority)
	}
	attrs << cx.Attribute{
		name:  'ts'
		value: cx.sv_of(ts)
	}
	attrs << cx.Attribute{
		name:  'prev-hash'
		value: cx.sv_of(prev_hash)
	}
	attrs << cx.Attribute{
		name:  'payload'
		value: cx.sv_of(payload_addr)
	}
	return cx.mk_element(cx.Element{
		name:  'entry-canonical'
		attrs: attrs
	})
}

// jrn_chain_hash — the entry's chain hash: the node lane for the default
// algorithm (byte-identical to jrn_compute_hash over jrn_canonical_bytes,
// store_node_lane_test.v), the text lane otherwise.
fn jrn_chain_hash(algo string, seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, payload_addr string) ?string {
	if algo == cx.cx_default_hash_algo {
		if h := store_node_hash(jrn_canonical_node(seq, tenant, stream, actor, authority,
			ts, prev_hash, payload_addr))
		{
			return h
		}
	}
	return jrn_compute_hash(algo, jrn_canonical_bytes(seq, tenant, stream, actor, authority,
		ts, prev_hash, payload_addr))
}

fn jrn_compute_hash(algo string, canonical string) ?string {
	// Route to the REAL per-algo digest (§4.2). I1 stream 19 (L31/L35):
	// cx_text_hash_algo now RETURNS the self-describing tagged address
	// (`sha2-256:<hex>`, multiformats registry names) — the journal's
	// private `sha256:`/`b3:` prefixes are gone with the epoch, one
	// registry everywhere.
	return cx.cx_text_hash_algo(canonical, algo) or { return none }
}

// ── building / parsing the [entry] value ──────────────────────────────────

fn jrn_build_entry(seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, hash string, payload_addr string) cx.Node {
	// cx-platform-store#189: the attributes sized once (nine at most) and pushed one by one —
	// the array grew 2 -> 4 -> 12 and the six-attribute literal was a copy of its own, an entry
	mut attrs := []cx.Attribute{cap: 9}
	attrs << jrn_seq_attr(seq)
	attrs << cx.Attribute{
		name:  'tenant'
		value: cx.sv_of(tenant)
	}
	// stream attr is present only for non-default streams; its absence means
	// `:default` (§2.1.1) — keeping default entries render-identical.
	if !jrn_is_default(stream) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'actor'
		value: cx.sv_of(actor)
	}
	attrs << cx.Attribute{
		name:  'authority'
		value: cx.sv_of(authority)
	}
	attrs << cx.Attribute{
		name:  'ts'
		value: cx.sv_of(ts)
	}
	attrs << cx.Attribute{
		name:  'prev-hash'
		value: cx.sv_of(prev_hash)
	}
	attrs << cx.Attribute{
		name:  'payload'
		value: cx.sv_of(payload_addr)
	}
	attrs << cx.Attribute{
		name:  'hash'
		value: cx.sv_of(hash)
	}
	// I1 row 11 (#720/L184): the PERSISTED entry carries the payload
	// ADDRESS only — embedding the event bytes here would defeat lawful
	// shredding (destroying the payload doc must destroy the bytes). The
	// read surface re-hydrates the [event] child from the store.
	return cx.mk_element(cx.Element{
		name:  'entry'
		attrs: attrs
	})
}

// jrn_parse_entry reparses a stored entry doc text back to its node.
fn jrn_parse_entry(text string) ?cx.Element {
	parsed := cx.parse(text) or { return none }
	if parsed.elements.len > 0 {
		e := parsed.elements[0]
		if e.is_element() {
			return *e.element()
		}
	}
	return none
}

// jrn_entry_attr reads a string attr off a parsed [entry].
pub fn jrn_entry_attr(e cx.Element, name string) string {
	for a in e.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return ''
}

// jrn_entry_event extracts the [event …] payload node from a parsed entry (the
// single child of the [event] wrapper).
pub fn jrn_entry_event(e cx.Element) cx.Node {
	for it in e.items {
		if it.is_element() {
			ite := it.element()
			if ite.name == 'event' {
				if ite.items.len == 1 {
					return ite.items[0]
				}
				return jrn_seq(ite.items.clone())
			}
		}
	}
	return jrn_null()
}

// jrn_resident_entry_bytes reports how many bytes of ENTRY TEXT this handle
// holds in process memory, summed over the default stream and every named
// stream (#1246). It is bounded by construction — jrn_entry_cache_slots per
// stream, independent of chain length — and the bounded-memory test in
// platform_journal_umbrella_test.v asserts exactly that, so an unbounded
// cache reintroduced here goes red on the day it is added rather than on the
// day a long-lived handle runs out of heap.
fn jrn_resident_entry_bytes(j &Journal) int {
	mut n := jrn_ecache_bytes(j.ecache)
	for _, st in j.named {
		n += jrn_ecache_bytes(st.ecache)
	}
	return n
}

// jrn_resident_entry_count is the same accounting in ENTRIES — the shape the
// bound is stated in (slots per stream), so the test reads as the invariant.
fn jrn_resident_entry_count(j &Journal) int {
	mut n := jrn_ecache_count(j.ecache)
	for _, st in j.named {
		n += jrn_ecache_count(st.ecache)
	}
	return n
}

// jrn_store_entry_text resolves one entry's canonical doc text from the store
// by chain coordinate: the entry alias is the seq→doc index (#1246 — the store
// is the source of truth; the handle's window is only a cache in front of it).
// Absent alias or absent doc is the ABSENCE channel, not an error.
fn jrn_store_entry_text(store_id int, tenant string, stream string, seq int) ?string {
	t, found, _ := jrn_store_entry_text_err(store_id, tenant, stream, seq)
	if !found {
		return none
	}
	return t
}

// jrn_store_entry_text_err — (text, found, fault). #1293: `verify` walked the
// chain through the tolerant form, so a store it could no longer reach read as
// a MISSING ENTRY and the walk answered `valid=false reason='seq-gap'` — a
// finding about the chain's integrity, for a transport fault. §3.6 has verify
// answering a FINDING, not a fault; a store that cannot be reached is neither,
// and saying "your chain has a gap" about a chain nobody read is the same
// misattribution this issue was filed for, one layer down.
fn jrn_store_entry_text_err(store_id int, tenant string, stream string, seq int) (string, bool, ?cx.Node) {
	// cx-platform-store#151: a laned entry is a frame of its run (journal_run_read.v)
	rt, rok := jrun_entry_text(store_id, tenant, stream, seq)
	if rok {
		return rt, true, none
	}
	dhash, ok, af := jrn_store_get_alias_err(store_id, jrn_entry_alias_s(tenant, stream, seq))
	if f := af {
		return '', false, f
	}
	if !ok {
		return '', false, none
	}
	return jrn_store_get_doc_text_err(store_id, dhash)
}

// jrn_entry_text returns the DEFAULT stream's canonical entry doc text for an
// absolute seq: the bounded window first, the store on a miss.
fn jrn_entry_text(j &Journal, seq int) ?string {
	t, found, _ := jrn_entry_text_err(j, seq)
	if !found {
		return none
	}
	return t
}

// jrn_entry_text_err — (text, found, fault), for the callers that must not
// read a store fault as a missing entry (#1293).
fn jrn_entry_text_err(j &Journal, seq int) (string, bool, ?cx.Node) {
	if t := jrn_ecache_get(j.ecache, seq) {
		return t, true, none
	}
	text, found, f := jrn_store_entry_text_err(j.store_id, j.tenant, '', seq)
	if fault := f {
		return '', false, fault
	}
	if !found {
		return '', false, none
	}
	jrn_ecache_put(j.ecache, seq, text)
	return text, true, none
}

// jrn_state_entry_text returns a NAMED stream's canonical entry doc text at an
// absolute seq — the stream's own bounded window, then the store. Below the
// stream's retained floor there is no entry to read (a compacted segment
// carries only boundary+1 .. head).
fn jrn_state_entry_text(j &Journal, stream string, st &StreamState, seq int) ?string {
	t, found, _ := jrn_state_entry_text_err(j, stream, st, seq)
	if !found {
		return none
	}
	return t
}

// jrn_state_entry_text_err — (text, found, fault), the named-stream twin of
// jrn_entry_text_err (#1293).
fn jrn_state_entry_text_err(j &Journal, stream string, st &StreamState, seq int) (string, bool, ?cx.Node) {
	if seq <= st.base_seq {
		return '', false, none
	}
	if t := jrn_ecache_get(st.ecache, seq) {
		return t, true, none
	}
	text, found, f := jrn_store_entry_text_err(j.store_id, j.tenant, stream, seq)
	if fault := f {
		return '', false, fault
	}
	if !found {
		return '', false, none
	}
	jrn_ecache_put(st.ecache, seq, text)
	return text, true, none
}

// jrn_entry_node returns the live [entry] node for seq (absolute), resolved
// from the store, or none if out of range.
fn jrn_entry_node(j &Journal, seq int) ?cx.Node {
	// cx-private#2106: an entry outside the bounded window is read as its node
	if !jrn_ecache_has(j.ecache, seq) {
		if n := jrn_store_entry_node_local(j.store_id, j.tenant, '', seq) {
			return jrn_hydrate_entry(j.store_id, n)
		}
	}
	text := jrn_entry_text(j, seq) or { return none }
	e := jrn_parse_entry(text) or { return none }
	return jrn_hydrate_entry(j.store_id, cx.mk_element(e))
}

// jrn_hydrate_entry re-attaches the [event] child to a persisted entry by
// resolving its payload ADDRESS (I1 row 11, #720/L184: the persisted form
// carries only the address; the READ surface presents the event). A
// missing payload doc — a lawful shred — leaves the entry event-less; a
// TOMBSTONED payload (the store answers the `[erased …]` tombstone text
// for the address — erasure_compliance §6) attaches the typed tombstone
// as a direct child, NEVER an [event]: the tombstone is the record OF the
// payload's destruction, not the entry's event — has-event stays false,
// so the L119 pass-through/erased= accounting is unchanged and readers
// get the attribution on the value channel.
fn jrn_hydrate_entry(store_id int, n cx.Node) cx.Node {
	if n.is_element() {
		ne := n.element()
		if ne.name == 'entry' {
			if jrn_entry_has_event(ne) {
				return n // journal.md §3.2: the event rides inside the entry
			}
			addr := jrn_entry_attr(ne, 'payload')
			if addr != '' {
				// cx-platform-store#151: a laned payload is its frame's bytes
				rp0, gone := jrun_hydrate_payload_st(store_id, ne, addr)
				if rp := rp0 {
					mut e := *ne
					e.items << cx.mk_element(cx.Element{
						name:  'event'
						items: [rp]
					})
					return cx.mk_element(e)
				}
				// cx-platform-store#181: its laned frame is erased — a document of the same
				// address (a later append's) does not bring it back
				if gone {
					return n
				}
				// cx-platform-store#181 step 2: a documents-mode entry at or before an erasure
				// of its payload reads erased — a later append put the document back for the
				// entries after the delete only (an erasure tombstone still answers)
				if jrun_erased_entry(store_id, ne, addr) {
					if text := jrn_store_get_doc_text(store_id, addr) {
						if tomb := jrn_tombstone_of(text, addr) {
							mut e := *ne
							e.items << cx.mk_element(tomb)
							return cx.mk_element(e)
						}
					}
					return n
				}
				// cx-private#2106: a local payload is read as its node (an element payload
				// is the event; anything else takes the text path below, as before)
				if pn := jrn_store_doc_node_local(store_id, addr) {
					if pn.is_element() && pn.element().name != 'erased' {
						mut e := *ne
						e.items << cx.mk_element(cx.Element{
							name:  'event'
							items: [pn]
						})
						return cx.mk_element(e)
					}
				}
				if text := jrn_store_get_doc_text(store_id, addr) {
					if tomb := jrn_tombstone_of(text, addr) {
						// the accessor ALIASES; `as` copied — so the copy is
						// explicit here, or the append would mutate the caller's
						// entry in place.
						mut e := *ne
						e.items << cx.mk_element(tomb)
						return cx.mk_element(e)
					}
					if parsed := jrn_parse_entry(text) {
						mut e := *ne
						e.items << cx.mk_element(cx.Element{
							name:  'event'
							items: [cx.mk_element(parsed)]
						})
						return cx.mk_element(e)
					}
					// Non-element payloads (scalar/text docs) hydrate via
					// the generic parse.
					if doc := cx.parse(text) {
						if doc.elements.len > 0 {
							mut e := *ne
							e.items << cx.mk_element(cx.Element{
								name:  'event'
								items: [doc.elements[0]]
							})
							return cx.mk_element(e)
						}
					} else {
						return n
					}
				}
			}
		}
	}
	return n
}

// jrn_tombstone_of discriminates a doc-read answer that is the `[erased …]`
// tombstone rather than the payload itself: through `get-doc-text` a
// tombstoned address answers the tombstone's text VERBATIM (#720 item 1),
// which by construction does NOT re-hash to the address (payload docs
// self-identify: hash(text) == addr; the tombstone is a different doc).
// Both marks are required — the rehash mismatch alone would misclassify
// corruption, the name alone would misclassify a user payload spelled
// `[erased …]` (which, stored normally, re-hashes to its own address).
fn jrn_tombstone_of(text string, addr string) ?cx.Element {
	if !text.starts_with('[erased ') {
		return none
	}
	if rehash := cx.cx_text_hash(text) {
		if rehash == addr {
			return none // a genuine payload that happens to be spelled [erased …]
		}
	}
	doc := cx.parse(text) or { return none }
	if doc.elements.len == 0 {
		return none
	}
	e0 := doc.elements[0]
	if e0.is_element() && e0.element().name == 'erased' {
		return *e0.element()
	}
	return none
}

// jrn_live_hash returns the stored content hash of the entry at absolute seq,
// or '' when out of range.
fn jrn_live_hash(j &Journal, seq int) string {
	text := jrn_entry_text(j, seq) or { return '' }
	e := jrn_parse_entry(text) or { return '' }
	return jrn_entry_attr(e, 'hash')
}

// ── clock ─────────────────────────────────────────────────────────────────
//
// The default clock is a controllable monotonic counter so fixtures are
// byte-stable (§4.3). opts.clock="2026-..." pins a fixed ts; otherwise the ts
// is derived deterministically from seq (a synthetic monotonic UTC), keeping
// `ts`/`hash` reproducible without a real wall-clock read (which would also
// pull a `clock` capability journal does not own). seq is the authority; ts is
// metadata (§4.3).

fn jrn_ts_for(opts cx.Node, seq int) string {
	if fixed := jrn_map_get(opts, 'clock') {
		if fixed != '' {
			return fixed
		}
	}
	// Synthetic monotonic UTC: the Unix epoch plus seq seconds, emitted as
	// a REAL ISO-8601 UTC-Z instant (I1 row 10, #712 / bitemporal L116 /
	// stream-12 ruling 20). The deterministic capability-free semantics
	// keep — epoch-anchored, monotonic non-decreasing with seq, byte-stable
	// per seq — but the FORM is now a spec-conformant datetime (the old
	// `epoch:HH:MM:SS` spelling was not a datetime and silently wrapped at
	// 24h). Real wall-clock ts remains the opts.clock opt-in.
	return jrn_ts_utc(i64(seq))
}

// jrn_ts_utc — `YYYY-MM-DDThh:mm:ssZ` for the Unix instant `secs` (UTC), byte
// for byte as time.unix + interpolation spells it, written digit by digit
// into one 20-byte allocation: no time.Time and no str_intp on the append
// path (cx-platform-store#151 ADDENDUM 6 F3; journal_ts_151_test.v pins the
// spelling). The date is the proleptic Gregorian civil date of the day count
// (days from 0000-03-01, eras of 400 years). An instant before 1970 or past
// 9999-12-31 (no fixed-width spelling) takes the interpolation path.
fn jrn_ts_utc(secs i64) string {
	if secs < 0 || secs >= 253_402_300_800 {
		t := time.unix(secs)
		return '${t.year:04}-${t.month:02}-${t.day:02}T${t.hour:02}:${t.minute:02}:${t.second:02}Z'
	}
	return jrn_ts_utc_at(unsafe { malloc_noscan(21) }, secs) or { '' }
}

// jrn_ts_utc_at — jrn_ts_utc's spelling written at dst (21 bytes: the 20 and a NUL), the
// string over it; none for an instant with no fixed-width spelling
@[direct_array_access]
fn jrn_ts_utc_at(dst &u8, secs i64) ?string {
	if secs < 0 || secs >= 253_402_300_800 {
		return none
	}
	days := int(secs / 86_400)
	mut rem := int(secs - i64(days) * 86_400)
	hh := rem / 3600
	rem -= hh * 3600
	mi := rem / 60
	ss := rem - mi * 60
	z := days + 719_468
	era := z / 146_097
	doe := z - era * 146_097
	yoe := (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := if mp < 10 { mp + 3 } else { mp - 9 }
	y := yoe + era * 400 + if m <= 2 { 1 } else { 0 }
	unsafe {
		mut b := dst
		b[0] = u8(`0` + y / 1000)
		b[1] = u8(`0` + y / 100 % 10)
		b[2] = u8(`0` + y / 10 % 10)
		b[3] = u8(`0` + y % 10)
		b[4] = `-`
		b[5] = u8(`0` + m / 10)
		b[6] = u8(`0` + m % 10)
		b[7] = `-`
		b[8] = u8(`0` + d / 10)
		b[9] = u8(`0` + d % 10)
		b[10] = `T`
		b[11] = u8(`0` + hh / 10)
		b[12] = u8(`0` + hh % 10)
		b[13] = `:`
		b[14] = u8(`0` + mi / 10)
		b[15] = u8(`0` + mi % 10)
		b[16] = `:`
		b[17] = u8(`0` + ss / 10)
		b[18] = u8(`0` + ss % 10)
		b[19] = `Z`
		b[20] = 0
		return tos(b, 20)
	}
}

// ── reload from the underlying store ───────────────────────────────────────
//
// On open/attach over a backend that already holds a chain (a reopened file://
// store), rebuild the registry entry cache + head from the persisted aliases.

// ── named-stream index (for reload across close/reopen, §2.1.1) ────────────
// A per-tenant doc listing the named streams ever appended to, so jrn_reload can
// repopulate them. The default stream needs no index (its head alias is fixed).

fn jrn_streams_index_alias(tenant string) string {
	return 'cx-journal/streams/${tenant}'
}

// jrn_read_stream_index_err — the names, plus the fault that makes an EMPTY
// index mean unknown rather than "no named streams" (#1293). A reload that
// silently saw no streams dropped every named stream's head on reopen.
fn jrn_read_stream_index_err(store_id int, tenant string) ([]string, ?cx.Node) {
	mut names := []string{}
	doc, found, f := jrn_get_meta_doc_err(store_id, jrn_streams_index_alias(tenant))
	if fault := f {
		return names, fault
	}
	mut seen := map[string]bool{}
	if found {
		// a store written before #784 P1: the index document, in first-append
		// order. Names are carried in a `name` ATTR (attrs round-trip through
		// the store losslessly; a bare child value can reparse as an element).
		for child in doc.items {
			if child.is_element() {
				ce := child.element()
				if ce.name == 's' {
					nm := jrn_entry_attr(ce, 'name')
					if nm != '' && nm !in seen {
						names << nm
						seen[nm] = true
					}
				}
			}
		}
	}
	// #784 P1: every named stream's genesis writes its own head alias, and
	// nothing else that names it — the streams are the head aliases under
	// the tenant's prefix (sorted by name), after the old index's
	pre := jrn_named_head_prefix(tenant)
	// cx-platform-store#151: a laned stream's genesis writes no head alias —
	// the streams holding runs are listed with the aliases, in name order
	run_names := jrun_stream_names(store_id, tenant)
	lst := store_stdlib_builtin('store-list-aliases', [jrn_store_handle(store_id),
		cx.mk_map([cx.mk_entry('prefix', cx.mk_string(pre))])]) or {
		return jrun_names_merged(names, mut seen, []string{}, run_names), none
	}
	if is_err_value(lst) {
		if jrn_err_code(jrn_innermost_err(lst)) == 'cx-err:CXER5012' {
			// a byte-source remote lists no aliases (and holds no journal)
			return names, none
		}
		return names, lst
	}
	mut alias_names := []string{}
	if lst.is_element() {
		for it in lst.element().items {
			if it.is_element() && it.element().name == 'alias' {
				an := it.element().attr('name')
				if an.len > pre.len && an.starts_with(pre) {
					alias_names << an[pre.len..]
				}
			}
		}
	}
	return jrun_names_merged(names, mut seen, alias_names, run_names), none
}

// jrn_named_head_prefix — the alias prefix of every named stream's head
// (jrn_head_alias_s), the streams' own record of the tenant (#784 P1)
fn jrn_named_head_prefix(tenant string) string {
	return 'cx-journal/head/${tenant}/s/'
}

// jrn_write_stream_index persists the stream index. Returns the [err] on
// failure, none on success (#644 — the index write is a wire op on remote).
fn jrn_write_stream_index(store_id int, tenant string, names []string) ?cx.Node {
	mut items := []cx.Node{}
	for n in names {
		items << cx.mk_element(cx.Element{
			name:  's'
			attrs: [
				cx.Attribute{
					name:  'name'
					value: cx.sv_of(n)
				},
			]
		})
	}
	if e := jrn_set_meta_alias(store_id, jrn_streams_index_alias(tenant), cx.mk_element(cx.Element{
		name:  'journal-streams'
		items: items
	}))
	{
		return e
	}
	return none
}

// jrn_index_stream — a newly-seen named stream's record (#644). Since #784
// P1 the stream's own head alias, written in the same scope, IS its record:
// a reopen lists the tenant's head aliases (jrn_read_stream_index_err). The
// old index document — read whole, searched and written whole at every new
// stream, O(n) a genesis and O(n^2) over n streams — is no longer written; a
// store that has one keeps it, and a reopen still reads it.
fn jrn_index_stream(store_id int, tenant string, stream string) ?cx.Node {
	return none
}

// jrn_reload rehydrates the head. Returns the STORE FAULT when one made the
// head unreadable, none otherwise (#1293): "no head pointer" and "the store
// did not answer" both used to land on the empty-partition branch, and
// `head_seq = 0, head_hash = genesis:` is a positive claim about a chain
// nobody read. Absence still means empty — that is the honest reading of an
// alias that is not there.
fn jrn_reload(mut j Journal) ?cx.Node {
	// cx-platform-store#175 step 2: a served journal's head through the daemon (journal-head),
	// never its head alias (refused on a laned stream, #188); the named streams load on touch
	served, hs, hh, sf := jrn_served_head(j.store_id, j.tenant)
	if served {
		if f := sf {
			return f
		}
		j.head_seq = hs
		j.head_hash = if hs > 0 { hh } else { jrn_genesis_prev }
		j.named_lazy = true
		return none
	}
	if f := jrn_reload_alias(mut j) {
		return f
	}
	// cx-platform-store#151 P3: a laned stream's head is its run directory's
	// (journal_run.v)
	if msh := store_lookup(j.store_id) {
		jrn_run_head_take(mut j, msh, '')
	}
	return none
}

fn jrn_reload_alias(mut j Journal) ?cx.Node {
	// Resolve the head pointer doc → seq + hash; if absent the partition is
	// empty. (The pointer is a [journal-head] doc, not a raw "seq:hash" alias
	// value — see jrn_set_meta_alias: the store rejects non-doc-hash values.)
	hd, found, hf := jrn_get_meta_doc_err(j.store_id, jrn_head_alias(j.tenant))
	if f := hf {
		return f
	}
	if !found {
		j.head_seq = 0
		j.head_hash = jrn_genesis_prev
		j.named_lazy = true
		return none
	}
	hs := jrn_entry_attr(hd, 'seq').int()
	hh := jrn_entry_attr(hd, 'hash')
	if hs < 1 || hh == '' {
		j.head_seq = 0
		j.head_hash = jrn_genesis_prev
		j.named_lazy = true
		return none
	}
	// #1246: reopen resolves the HEAD only. Entry text stays in the store and
	// is read by seq on demand — the old loop faulted the whole chain into the
	// handle at open, which made open O(chain) in both time and resident bytes.
	j.head_seq = hs
	j.head_hash = hh
	// cx-private#2037 W2: the named streams load on first touch
	// (jrn_named_get), every one of them only before a walk of them all
	// (jrn_named_all) — not here, where a store of 10 M aggregates read and
	// held every stream's head before the open answered
	j.named_lazy = true
	return none
}

// jrn_reload_named repopulates the named streams (§2.1.1) from the persisted
// index + each stream's head alias + entry aliases (for file:// across reopen).
fn jrn_reload_named(mut j Journal) ?cx.Node {
	names, nf := jrn_read_stream_index_err(j.store_id, j.tenant)
	if f := nf {
		return f
	}
	for name in names {
		shd, found, sf := jrn_get_meta_doc_err(j.store_id, jrn_head_alias_s(j.tenant, name))
		if f := sf {
			return f
		}
		// cx-platform-store#151: a laned stream's head is its runs'
		shs, shh := jrun_head_over(j.store_id, j.tenant, name, if found {
			jrn_entry_attr(shd, 'seq').int()
		} else {
			0
		}, if found { jrn_entry_attr(shd, 'hash') } else { '' })
		if shs < 1 || shh == '' {
			continue
		}
		j.named[name] = &StreamState{
			head_seq:    shs
			head_hash:   shh
			base_seq:    0
			seam_anchor: jrn_genesis_prev
			ecache:      &JrnEntryCache{}
		}
		jrn_keep_floor(mut j, name)
	}
	return none
}

// ── store composition helpers (call store native prims directly) ───────────

// jrn_flush_hold / jrn_flush_release scope a #614 group commit over the
// journal's backing store: N appends inside the scope stage in memory and
// land as ONE backend flush at release. The caller must not acknowledge
// any append in the scope until release returns.
pub fn jrn_flush_hold(jnode cx.Node) {
	j, _, ok := jrn_get_open(jnode)
	if !ok {
		return
	}
	mut ms := store_lookup(j.store_id) or { return }
	store_flush_hold(mut ms)
}

pub fn jrn_flush_release(jnode cx.Node) ! {
	j, _, ok := jrn_get_open(jnode)
	if !ok {
		return
	}
	mut ms := store_lookup(j.store_id) or { return }
	store_flush_release(mut ms)!
}

fn jrn_store_put_doc(store_id int, doc cx.Node) ?string {
	h, _ := jrn_store_put_doc_err(store_id, doc)
	if h == '' {
		return none
	}
	return h
}

// jrn_store_put_doc_err is the cause-carrying variant (#644): returns
// (hash, none) on success, ('', the underlying [err]) on failure — so the
// append path can surface WHY a persist failed (capability denial, auth
// rejection, transport) instead of the bare "could not persist" mask that
// cost the reporter a debugging round.
fn jrn_store_put_doc_err(store_id int, doc cx.Node) (string, ?cx.Node) {
	return jrn_store_put_doc_prep_err(store_id, doc, none)
}

// jrn_put_args — the store-put-doc arguments a journal write passes (the
// errs=:permit opts below); store_put_prep reads the same list.
fn jrn_put_args(store_id int, doc cx.Node) []cx.Node {
	permit := cx.mk_element(cx.Element{
		name:  'opts'
		attrs: [cx.Attribute{
			name:  'errs'
			value: cx.sv_of('permit')
		}]
	})
	return [jrn_store_handle(store_id), doc, permit]
}

// jrn_store_put_doc_prep_err — jrn_store_put_doc_err with the doc's PutPrep
// computed by the caller outside the store's op-lock (#784 S0), or none.
fn jrn_store_put_doc_prep_err(store_id int, doc cx.Node, prep ?PutPrep) (string, ?cx.Node) {
	// RULED: CO-8 — the journal is NOT an err-at-boundary refusal point:
	// an error event is a first-class record, so the journal's own store
	// writes carry the errs=:permit the CO-2 guard reads. Without it the
	// store-side CXER0275 fired on every event (and every fabric emit,
	// which rides this funnel) containing an [err] at rest — the exemption
	// defeated by its own plumbing.
	r := store_stdlib_builtin_with('store-put-doc', jrn_put_args(store_id, doc), prep) or {
		return '', none
	}
	if r.is_string() {
		return r.string_value(), none
	}
	if is_err_value(r) {
		return '', r
	}
	return '', none
}

// ── §8: an inherited store fault propagates AS-IS ──────────────────────────
//
// journal.md §8 is normative on this and the implementation did not honour it:
// `CXER4600` is for a partition that is unusable while the backend is
// REACHABLE, and "inherited `store` backend faults (propagate as-is, not
// remapped)". `jrn_err_caused` always stamps the CALLER's code, so a dead
// store came back as (#1293):
//
//   E_JOURNAL_OPEN_FAILED: journal store rejected the open-time algo stamp …
//     [cause E_JOURNAL_OPEN_FAILED: could not persist metadata doc …
//       [cause CXER1101 E_STORE_BACKEND_UNREACHABLE: … socket error: 61]]]
//
// The headline said the store REJECTED something — an algorithm disagreement
// — when the store was never reached, and a caller printing `@message` (every
// http handler's error line does) chases hash algorithms before finding the
// dial failure three causes down.

// jrn_err_code reads the code= off an [err] VALUE (mk_err shape), the mirror
// of jrn_err_text.
fn jrn_err_code(n cx.Node) string {
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == 'code' {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

// jrn_innermost_err walks the [cause [err …]] chain to its DEEPEST [err] and
// answers that. A chain with no cause child answers the node itself.
fn jrn_innermost_err(n cx.Node) cx.Node {
	mut cur := n
	// Bounded: a cause chain is built by this file and is a handful of links
	// deep, but a bound means a cycle can never hang a refusal path.
	for _ in 0 .. 32 {
		if !cur.is_element() {
			return cur
		}
		mut next := cx.mk_element(cx.Element{})
		mut found := false
		for it in cur.element().items {
			if it.is_element() && it.element().name == 'cause' && it.element().items.len > 0 {
				cand := it.element().items[0]
				if is_err_value(cand) {
					next = cand
					found = true
				}
				break
			}
		}
		if !found {
			return cur
		}
		cur = next
	}
	return cur
}

// jrn_is_inherited_store_fault reports whether a code is one journal.md §8
// names as propagating AS-IS rather than being remapped at this boundary:
// store's own CXER11xx band, plus the shared capability-denial and
// cancellation codes §8 lists beside it.
fn jrn_is_inherited_store_fault(errcode string) bool {
	// NOT named `code`: that is an IMPORT symbol in this module, and V refuses
	// the shadow ("duplicate of an import symbol `code`") — caught by the prod
	// build, which is why a merge waits on `make test-changed`.
	if errcode == 'cx-err:CXER0271' || errcode == 'cx-err:CXER0260' {
		return true
	}
	// cx-platform-store#188: a daemon's refusal of a run-lane stream over the wire is the
	// store's answer, as it stands (DESIGN-188: one code, on every verb)
	if errcode == sx_err_journal_lane {
		return true
	}
	return errcode.starts_with('cx-err:CXER11')
}

// jrn_strip_symbol drops a leading `E_SOMETHING: ` symbol from a message, so
// the journal's step can be quoted inside another error's headline without
// two symbols fighting for the front of the line.
fn jrn_strip_symbol(message string) string {
	if !message.starts_with('E_') {
		return message
	}
	i := message.index(': ') or { return message }
	return message[i + 2..]
}

// jrn_err_from_store is a DROP-IN replacement for jrn_err_caused at every site
// that wraps a failure coming from the backing store — same arguments, and
// byte-identical behaviour when the cause is not a store fault.
//
// When any link of the cause chain carries an inherited fault (§8), that
// fault's CODE and MESSAGE become the headline and the journal's own step is
// quoted after it; the whole original chain is preserved as the [cause] child
// either way, so nothing is lost, only reordered so that the outermost message
// names the innermost fault. #1293: a caller printing `@message` — which is
// what every http handler's error line does — now reads the dial failure
// first instead of finding it three causes down.
fn jrn_err_from_store(fallback_code string, message string, cause cx.Node) cx.Node {
	inner := jrn_innermost_err(cause)
	inner_code := jrn_err_code(inner)
	if jrn_is_inherited_store_fault(inner_code) {
		msg := jrn_err_text(inner)
		if msg != '' {
			return jrn_err_caused(inner_code, '${msg} (journal: ${jrn_strip_symbol(message)})',
				cause)
		}
	}
	return jrn_err_caused(fallback_code, message, cause)
}

// jrn_append_held_err — the answer of an append whose commit write failed
// (https://github.com/cx-home/cx-platform-store/issues/220, store.md F6): the store's own error
// for a failed persist (store_persist_err: CXER1116 E_STORE_WRITE_FAILED), with the entry's
// `seq=` and `held=true`. The entry is in the open journal at that seq (the head names it) and is
// written with the next commit, or by the close: a caller must not append it again.
fn jrn_append_held_err(mut msh MemStore, seq int, why string) cx.Node {
	store_lock_enter(mut msh)
	msh.append_held = true
	store_lock_exit(mut msh)
	e := store_persist_err(msh, why)
	return mk_err_attrs(jrn_err_code(e), '${jrn_err_text(e)} (journal: the entry at seq ${seq} is held by the open journal and is written with the next commit; do not append it again)',
		[
		cx.Attribute{
			name:  'seq'
			value: cx.sv_of(i64(seq))
		},
		cx.Attribute{
			name:  'held'
			value: cx.sv_of(true)
		},
	])
}

pub fn jrn_store_get_doc_text(store_id int, hash string) ?string {
	// Route through the BUILTIN arm, not the internal doc reads: the arm
	// carries the per-backend resolution paths — object-graph stores keep
	// docs in the graph, and a cx-store:// client resolves the ref +
	// reconstructs over the OBJECT WIRE (#644; the internal
	// store_doc_present/store_doc_text pair sees only local state and made
	// remote meta docs — head/algo pointers — unreadable on reattach). The
	// store funnel is reentrant (#628), so this is safe under a held
	// group-commit scope.
	t, found, _ := jrn_store_get_doc_text_err(store_id, hash)
	if !found {
		return none
	}
	return t
}

// jrn_store_get_doc_text_err is the same read, keeping absence and FAULT
// apart: (text, found, fault). #1293 — the tolerant form above collapsed the
// two, and its own comment said so ("absence or err → the caller's
// absent-meta path"). A CXER1101 from a store that was never reached then
// became a POSITIVE statement about the chain: a read-only open SUCCEEDED,
// answering `[journal handle=1 … head-seq=0 head-hash='genesis:']` for a
// partition nobody had looked at. The write helpers (jrn_store_put_doc_err,
// jrn_store_set_alias) already had this shape; only the read side omitted it.
fn jrn_store_get_doc_text_err(store_id int, hash string) (string, bool, ?cx.Node) {
	// cx-platform-store#151: a laned payload read by its address (journal_run_read.v)
	if rt := jrun_doc_text(store_id, hash) {
		return rt, true, none
	}
	r := store_stdlib_builtin_inner('store-get-doc-text', [jrn_store_handle(store_id),
		jrn_str(hash)]) or { return '', false, none }
	if r.is_string() {
		return r.string_value(), true, none
	}
	if is_err_value(r) {
		return '', false, r
	}
	return '', false, none
}

// jrn_store_doc_node_local answers a document of a LOCAL object-graph store as its node
// (store_doc_node, cx-platform-store#43: the stored nodes, which are the parse of the
// canonical text the content hash is of) — no render to text and no parse back
// (cx-private#2106 R2: the two were ~55 % of a fold). none sends the caller down the text
// path, which keeps every other answer as it was: a remote or object-wire store, the
// `document` model, a malformed address, a tombstone, an opaque document, absence, a
// whole-document root a failed open classifies (shredded / unavailable).
fn jrn_store_doc_node_local(store_id int, hash string) ?cx.Node {
	ms := store_lookup(store_id) or { return none }
	if !store_objgraph_active(ms) || ms.model == 'document' || ms.remote != unsafe { nil } {
		return none
	}
	if _ := store_objwire_client(ms) {
		return none
	}
	if _ := store_addr_shape_err(hash) {
		return none
	}
	{
		mut m := unsafe { ms }
		store_lock_enter(mut m)
		tomb := hash in ms.erased
		store_lock_exit(mut m)
		if tomb {
			return none
		}
	}
	if store_root_is_blob(ms, hash) {
		return none
	}
	n := store_doc_node(ms, hash) or { return none }
	return n
}

// jrn_store_entry_node_local is jrn_store_entry_text's node twin: the entry alias, then
// the entry document as its node; none on any answer the text path must give.
fn jrn_store_entry_node_local(store_id int, tenant string, stream string, seq int) ?cx.Node {
	// cx-platform-store#151: a laned entry is a frame of its run (journal_run_read.v)
	if rn := jrun_entry_node(store_id, tenant, stream, seq) {
		return rn
	}
	dhash, ok, af := jrn_store_get_alias_err(store_id, jrn_entry_alias_s(tenant, stream, seq))
	if _ := af {
		return none
	}
	if !ok || dhash == '' {
		return none
	}
	n := jrn_store_doc_node_local(store_id, dhash) or { return none }
	if n.is_element() && n.element().name == 'entry' {
		return n
	}
	return none
}

// jrn_err_caused builds a journal error carrying the underlying failure as
// its [cause] child (#644): the persist mask ("could not persist entry …")
// hid the real reason (a capability denial, an auth rejection, a transport
// failure) and cost the reporter a debugging round.
fn jrn_err_caused(errcode string, message string, cause cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'err'
		attrs: [
			cx.Attribute{
				name:  'code'
				value: cx.sv_of(errcode)
			},
			cx.Attribute{
				name:  'message'
				value: cx.sv_of(message)
			},
		]
		items: [
			cx.mk_element(cx.Element{
				name:  'cause'
				items: [cause]
			}),
		]
	})
}

// jrn_store_set_alias writes one chain pointer. Returns the [err] node on
// failure, none on success (the cap_guard shape: `if e := … { return e }`).
// Reporting failure matters (#644): on a remote-backed store an alias write
// is a wire op that can genuinely fail (auth, transport, target refusal),
// and swallowing it silently strands the entry pointer / head — the chain
// would read as shorter than its durable entries.
fn jrn_store_set_alias(store_id int, name string, hash string) ?cx.Node {
	if leanapp_on() {
		// cx-private#2037 P32X: a local store's alias write made directly
		// (store_leanapp_2037.v)
		st, af := jrn_store_set_alias_local(store_id, name, hash)
		if st == 1 {
			return none
		}
		if st == 3 {
			return af
		}
	}
	r := store_stdlib_builtin('store-set-alias', [jrn_store_handle(store_id), jrn_str(name),
		jrn_str(hash)]) or { return none }
	if is_err_value(r) {
		return r
	}
	return none
}

pub fn jrn_store_get_alias(store_id int, name string) ?string {
	v, found, _ := jrn_store_get_alias_err(store_id, name)
	if !found {
		return none
	}
	return v
}

// jrn_store_get_alias_err — (value, found, fault), the #1293 shape. An alias
// read against an unreachable store answered "no alias", which is how
// `{create: "false"}` came back as a bare CXER4601 "no partition for tenant"
// with NO cause chain at all — strictly worse than the filed defect, because
// there was no thread to pull.
fn jrn_store_get_alias_err(store_id int, name string) (string, bool, ?cx.Node) {
	if leanapp_on() {
		// P22X step 6: a local store's alias read directly (store_leanapp_2037.v)
		dh, st, af := jrn_store_alias_local(store_id, name)
		if st != 0 {
			return dh, st == 1, af
		}
	}
	// the name may be a caller's buffer (jrn_head_alias_in): the builtin's node gets its own copy
	r := store_stdlib_builtin('store-get-alias', [jrn_store_handle(store_id), jrn_str(name.clone())]) or {
		return '', false, none
	}
	if r.is_string() {
		return r.string_value(), true, none
	}
	if is_err_value(r) {
		return '', false, r
	}
	return '', false, none // absence (empty seq) → no alias
}

// ── doc-backed metadata pointers (head + algo) ─────────────────────────────
//
// The store's alias model is CONTENT-ADDRESSED: store-set-alias REJECTS any
// value that is not an existing doc-hash (store.v → CXER1121). So a raw
// "seq:hash" head pointer or a bare algo name CANNOT be stored as an alias
// value — store-set-alias silently fails and the pointer never persists.
// That is why reopen never rehydrated the chain (head pointer absent) and why
// stashing the algo string in the alias then comparing it to the algo NAME
// conflated a doc-hash with a name (the CXER4602-on-reopen bug). Both pointers
// are therefore persisted as tiny DOCS and the alias references the doc-hash,
// exactly like entry docs; reads resolve the alias → doc → attribute.

// jrn_set_meta_alias persists a metadata doc and points its alias at it.
// Returns the [err] node on failure, none on success (#644 — see
// jrn_store_set_alias). A failed doc put is reported the same way.
pub fn jrn_set_meta_alias(store_id int, name string, doc cx.Node) ?cx.Node {
	h, put_err := jrn_store_put_doc_err(store_id, doc)
	if h == '' {
		if pe := put_err {
			// #1293: the middle link of the filed chain. It stamped CXER4600
			// over the store's CXER1101 and then jrn_open stamped CXER4600
			// again over THAT, so the innermost fault was two levels down and
			// the outermost message named neither.
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not persist the metadata doc for ${name}',
				pe)
		}
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not persist metadata doc for ${name}')
	}
	if e := jrn_store_set_alias(store_id, name, h) {
		return e
	}
	return none
}

// jrn_stamp_algo — the chain algo's stamp at a journal's open or attach, ONE
// commit at `barrier` (cx-platform-store#151 S1). The stamp is a fresh
// journal's first write and holds no acknowledged record: every later commit's
// flush orders it before that commit's bytes (`barrier`) or drains it with them
// (`full`), and an open whose stamp a power loss took stamps again. A full
// device flush here made every new store pay 4 F_FULLFSYNC whatever level its
// commits asked (the manifest, the log's header, the doc and the alias).
fn jrn_stamp_algo(store_id int, tenant string, algo string) ?cx.Node {
	mut ms := store_lookup(store_id) or {
		return jrn_set_meta_alias(store_id, jrn_algo_alias(tenant), jrn_algo_doc_node(algo))
	}
	store_flush_hold(mut ms)
	if e := jrn_set_meta_alias(store_id, jrn_algo_alias(tenant), jrn_algo_doc_node(algo)) {
		store_flush_release(mut ms) or {}
		return e
	}
	store_note_commit_level(mut ms, .barrier)
	store_flush_release(mut ms) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the algo stamp did not flush: ${err.msg()}')
	}
	return none
}

// jrn_get_meta_doc resolves an alias to its backing metadata-doc element.
fn jrn_get_meta_doc(store_id int, name string) ?cx.Element {
	e, found, _ := jrn_get_meta_doc_err(store_id, name)
	if !found {
		return none
	}
	return e
}

// jrn_get_meta_doc_err — (doc, found, fault). Both hops can fault, and either
// one faulting means the answer "no such metadata" is UNKNOWN rather than no
// (#1293). Callers that legitimately tolerate absence — the entry loops, the
// segment and shred-generation reads — keep using jrn_get_meta_doc above; the
// callers that derive a POSITIVE claim about the chain from absence use this.
fn jrn_get_meta_doc_err(store_id int, name string) (cx.Element, bool, ?cx.Node) {
	empty := cx.Element{}
	dhash, ok, af := jrn_store_get_alias_err(store_id, name)
	if f := af {
		return empty, false, f
	}
	if !ok {
		return empty, false, none
	}
	text, tok, tf := jrn_store_get_doc_text_err(store_id, dhash)
	if f := tf {
		return empty, false, f
	}
	if !tok {
		return empty, false, none
	}
	pe := jrn_parse_entry(text) or { return empty, false, none }
	return pe, true, none
}

fn jrn_head_doc(seq int, hash string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'journal-head'
		attrs: [
			cx.Attribute{
				name:  'seq'
				value: cx.sv_of(i64(seq))
			},
			cx.Attribute{
				name:  'hash'
				value: cx.sv_of(hash)
			},
		]
	})
}

fn jrn_algo_doc_node(algo string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'journal-algo'
		attrs: [cx.Attribute{
			name:  'algo'
			value: cx.sv_of(algo)
		}]
	})
}

// jrn_read_algo returns the persisted chain algo for a tenant ('' if none).
fn jrn_read_algo(store_id int, tenant string) string {
	a, _ := jrn_read_algo_err(store_id, tenant)
	return a
}

// jrn_read_algo_err — the algo, plus the fault that makes '' mean UNKNOWN
// rather than "no algo recorded" (#1293). open/attach take this form: '' from
// an unreachable store used to mean "fresh partition", which is what sent the
// open on to stamp an algo into a store it had never reached and produced the
// filed headline.
fn jrn_read_algo_err(store_id int, tenant string) (string, ?cx.Node) {
	e, found, f := jrn_get_meta_doc_err(store_id, jrn_algo_alias(tenant))
	if fault := f {
		return '', fault
	}
	if !found {
		return '', none
	}
	return jrn_entry_attr(e, 'algo'), none
}

// jrn_store_handle re-materializes a `[store handle=N …]` element for a store
// id (store native prims read the handle off the element).
pub fn jrn_store_handle(store_id int) cx.Node {
	ms := store_lookup(store_id) or {
		return cx.mk_element(cx.Element{
			name:  'store'
			attrs: [cx.Attribute{
				name:  'handle'
				value: cx.sv_of(i64(store_id))
			}]
		})
	}
	return store_handle_element(store_id, ms)
}

// ── env-free primitive dispatch (no $fn verbs) ─────────────────────────────

// journal_stdlib_builtin is the journal-op funnel. #642: every op on an
// EXISTING handle serializes on that journal's OWN mutex (jmu) — append,
// read, since, verify, and compact share the entries cache / head state /
// named-stream map, and the fabric daemon's pump reads run CONCURRENTLY
// with the sequencer's appends once they leave srv.mu. open/attach CREATE
// the instance and take no instance lock; ops never nest, so the plain
// mutex is correct. An op whose handle doesn't resolve falls through
// unlocked — the inner arm answers with its precise invalid-handle error.
pub fn journal_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if name == 'journal-open' {
		return jrn_erase_checked(jrn_open(args))
	}
	if name == 'journal-attach' {
		return jrn_erase_checked(jrn_attach(args))
	}
	mut hold := JmuHold{}
	if args.len > 0 {
		if id := jrn_handle_of(args[0]) {
			if mut j := journal_lookup(id) {
				if name == 'journal-append' && args.len >= 3 && j.group == '' && !j.read_only {
					// the event's own render and hash, off the jmu
					if msp := store_lookup(j.store_id) {
						mut lm := lap_mark()
						// connector#55 P2: an append the run lane takes needs its payload's
						// canonical bytes and address alone (the lane writes no payload doc);
						// a stream that keeps only its newest is not known here, and its
						// classic append preps under the jmu as a miss does
						if jrn_run_lane_takes(j, msp, jrn_map_stream(args[2]) or { '' }, false,
							args[1])
						{
							if c, a := jrn_run_payload(args[1]) {
								hold.run_pre = JrnRunPre{
									ok:    true
									canon: c
									addr:  a
								}
							}
						}
						if !hold.run_pre.ok {
							// P22X step 2 (c): over a pooled hash scratch with CX_2037_LEANAPP=1
							pp := if leanapp_on() {
								lap_doc_prep(msp, args[1])
							} else {
								store_put_prep(msp, 'store-put-doc', jrn_put_args(j.store_id,
									args[1]))
							}
							hold.pay_ok = pp.ok
							hold.pay_prep = pp
						}
						lap_at(mut lm, 21)
						stdatomic.add_u64(&g_jrn_pre_preps, 1)
					}
				}
				hold.gate = j.jmu
				if name == 'journal-append' && args.len >= 3 && jrn_append_shares(j) {
					// cx-private#2037: an append holds the jmu shared and its
					// stream's lock — appends to disjoint streams stage side
					// by side; it applies the advances its stream lock's
					// earlier appends left (jrn_pend_sweep_list)
					hold.gate.rlock()
					sname := jrn_map_stream(args[2]) or { '' }
					hold.stripe = hold.gate.stripe(if jrn_is_default(sname) { '' } else { sname })
					hold.mu = hold.stripe.lk
					hold.mu.@lock()
					stdatomic.add_u64(&g_jrn_stream_takes, 1)
					stdatomic.add_u64(&g_jrn_jmu_takes, 1)
					jrn_pend_sweep_list(mut j, mut hold.stripe.pend)
					jrn_named_trim(mut j, mut hold.stripe)
				} else {
					hold.gate.@lock()
					stdatomic.add_u64(&g_jrn_jmu_takes, 1)
					jrn_pend_sweep(mut j)
				}
			}
		}
	}
	// cx-platform-store#17: an append on a handle lets go of jmu while it waits
	// for the store's group commit, so the appends of every thread sharing one
	// handle share a flush instead of paying one each behind the mutex.
	// cx-private#2037 W1: it does not take the jmu again after the wait — the
	// next op on the handle advances the head for it (jrn_pend_sweep)
	r := journal_stdlib_builtin_held(name, args, mut hold) or {
		jmu_hold_release(mut hold)
		return none
	}
	jmu_hold_release(mut hold)
	return r
}

// jrn_append_shares — whether an append on this handle takes the jmu shared
// and its stream's lock: a handle that writes its own store's chains. A
// handle of a replication group or a placement (its append is a request to
// the group, and the handle's routing state is the handle's), one that keeps
// a pinned head, and a read-only one take the jmu whole, as every other verb.
fn jrn_append_shares(j &Journal) bool {
	return j.group == '' && !j.placed && !j.read_only && !j.pin_on
}

// jmu_hold_release — the funnel lets go of what it still holds of the jmu.
fn jmu_hold_release(mut hold JmuHold) {
	if hold.gate == unsafe { nil } || hold.let_go {
		return
	}
	hold.let_go = true
	if hold.mu != unsafe { nil } {
		hold.mu.unlock()
		hold.gate.runlock()
	} else {
		hold.gate.unlock()
	}
}

fn journal_stdlib_builtin_held(name string, args []cx.Node, mut hold JmuHold) ?cx.Node {
	// cx-platform-store#175 step 2: a journal served by a daemon on store-journal-served reads
	// and appends through it
	if r := jrn_served_route(name, args) {
		return r
	}
	if name == 'journal-append' && hold.gate != unsafe { nil } {
		return jrn_append_as(args, false, mut hold)
	}
	return journal_stdlib_builtin_op(name, args)
}

fn journal_stdlib_builtin_op(name string, args []cx.Node) ?cx.Node {
	match name {
		'journal-close' {
			return jrn_close(args)
		}
		'journal-append' {
			return jrn_append(args)
		}
		'journal-append-all' {
			// cx-platform-store#151 P2: N appends to one stream as ONE commit
			ap := jrn_all_args(args) or { return mk_err('cx-err:CXER0100', err.msg()) }
			return jrn_append_all(ap)
		}
		'journal-read' {
			if mut g := jrn_group_of(args) {
				return jrn_group_read(mut g, name, args)
			}
			return jrn_read(args)
		}
		'journal-slice' {
			if mut g := jrn_group_of(args) {
				return jrn_group_read(mut g, name, args)
			}
			return jrn_slice(args)
		}
		'journal-since' {
			if mut g := jrn_group_of(args) {
				return jrn_group_read(mut g, name, args)
			}
			return jrn_since(args)
		}
		'journal-query' {
			return jrn_query(args)
		}
		'journal-source' {
			return jrn_source(args)
		}
		'journal-head' {
			if mut g := jrn_group_of(args) {
				return jrn_group_head(mut g, args, jrn_head(args) or { jrn_empty() })
			}
			return jrn_head(args)
		}
		'journal-head-fresh' {
			if mut g := jrn_group_of(args) {
				return jrn_group_head(mut g, args, jrn_head_fresh(args) or { jrn_empty() })
			}
			return jrn_head_fresh(args)
		}
		'journal-streams' {
			return jrn_streams(args)
		}
		'journal-txn-read' {
			return jrn_txn_read(args)
		}
		'journal-txn-append' {
			return jrn_txn_append(args)
		}
		'journal-verify' {
			return jrn_verify(args)
		}
		'journal-verify-slice' {
			return jrn_verify_slice(args)
		}
		'journal-ingest-stream' {
			// stream 9 (#681, L173): replica-local stream ingestion — the
			// identity-preserving re-land (append re-hashes by design).
			return jrn_ingest_stream(args)
		}
		'journal-register-replica' {
			return jrn_register_replica(args)
		}
		'journal-deregister-replica' {
			return jrn_deregister_replica(args)
		}
		'journal-temporal-slice' {
			return jrn_temporal_slice(args)
		}
		'journal-legal-holds' {
			return jrn_legal_holds(args)
		}
		'journal-shred-generation' {
			return jrn_shred_generation(args)
		}
		'journal-segment-disposed' {
			return jrn_segment_disposed(args)
		}
		'journal-lineage-path' {
			return jrn_lineage_path(args)
		}
		'journal-overlaps' {
			return jrn_overlaps(args)
		}
		'journal-contains-instant' {
			return jrn_contains_instant(args)
		}
		'journal-snapshot-verify' {
			return jrn_snapshot_verify(args)
		}
		'journal-retain' {
			return jrn_retain(args)
		}
		'journal-seq-at' {
			return jrn_seq_at(args)
		}
		'journal-compact' {
			return jrn_compact(args)
		}
		'journal-rotate' {
			return jrn_rotate(args)
		}
		else {
			return none
		}
	}
}

// ── open / attach / close ──────────────────────────────────────────────────

// The AT-REST posture keys a journal open forwards to its backing store open
// (store.md §9 + §3 framing). #785: before this, `journal-open` had no at-rest
// spelling at all — sealing a journal's backing store meant opening the store
// yourself (`store-open-opts`) and reaching the chain through
// `journal-attach`, so every DERIVED open (a rotate/compact target) was
// PLAINTEXT by construction.
const jrn_at_rest_keys = ['encrypt-key-id', 'encoding', 'compression']

// jrn_identity_keys are the backing store's client-identity open-opts a
// journal open forwards (cx-private#1098; store.md §6.4).
const jrn_identity_keys = ['xsp-did', 'xsp-seed-env']

// jrn_durability_keys — the backing store's commit-level open-opts a journal
// open forwards (RULED: AUDIT-FLUSH (a), cx-platform-connector#55): the
// store's default `durability` and, at `background`, its flusher's
// `flush-interval-ms` (store.md §10.1, DUR-1) — a connector run's audit
// records flushed as a group. The store refuses a value it does not know
// CXER1100, and so the open; absent, the store's default (`full`) stands.
const jrn_durability_keys = ['durability', 'flush-interval-ms']

// jrn_at_rest_attrs answers the store-open options a DERIVED open — a rotate
// or compact TARGET — must inherit from the source chain's backing store
// (#785). Opening the target bare had three costs: an encrypted journal could
// not rotate at all (the fresh target opened plaintext and the payload-doc
// carry then refused CXER1144 custody — correctly, leaving the composition
// unusable); a rotation carrying no subject payload silently DOWNGRADED the
// at-rest posture at every segment boundary; and an EXISTING encrypted store
// named as the target failed outright (self-describing reopen needs the key).
// `head-fresh` already performs exactly this inheritance for its read-only
// substrate reopen (§4.4) — rotate/compact now speak the same rule.
//
// Precedence, highest first:
//  1. an EXPLICIT key on the caller's rotate/compact `opts` — key-per-segment
//     policies (each sealed segment under its own KEK) ride here;
//  2. the target URL's own `?encoding=` / `?compression=` query, when it
//     states one (framing has a URI spelling; `encrypt-key-id` has none);
//  3. the source store's posture.
//
// Framing (`encoding`/`compression`) inherits only ACROSS THE SAME SCHEME: a
// `file://` → `s3://` rotation must not carry `object-per-key` into a
// substrate with no such framing. `encrypt-key-id` inherits ALWAYS — a target
// that cannot seal then refuses LOUDLY (store.md §9 fail-closed), which is the
// only honest answer; it must never degrade to a silent plaintext write.
fn jrn_at_rest_attrs(src_store int, target_url string, opts cx.Node) []cx.Attribute {
	mut out := []cx.Attribute{}
	ms := store_lookup(src_store) or { return out }
	mut key_id := ms.enc_key_id
	if v := jrn_map_get(opts, 'encrypt-key-id') {
		key_id = v
	}
	if key_id != '' {
		out << cx.Attribute{
			name:  'encrypt-key-id'
			value: cx.sv_of(key_id)
		}
	}
	_, qparams, _ := store_normalize_uri(target_url)
	same_scheme := store_url_scheme(target_url) == store_url_scheme(ms.url)
	// The source's EFFECTIVE framing: a store reopened self-describingly
	// records its framing in the backend, while `encoding` stays the neutral
	// `cxbin` — so read object-per-key off the backend or a rotation would
	// land the new hot window in a pack while the source was object-per-key.
	mut src_encoding := ms.encoding
	if ms.backend == 'cxobj' && src_encoding in ['', 'cxbin'] {
		src_encoding = 'object-per-key'
	}
	for pair in [['encoding', src_encoding], ['compression', ms.compression]] {
		key := pair[0]
		if v := jrn_map_get(opts, key) {
			if v != '' {
				out << cx.Attribute{
					name:  key
					value: cx.sv_of(v)
				}
			}
			continue
		}
		if key in qparams {
			continue
		}
		if same_scheme && pair[1] != '' {
			out << cx.Attribute{
				name:  key
				value: cx.sv_of(pair[1])
			}
		}
	}
	return out
}

fn jrn_open(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: open expects (store-url, tenant)')
	}
	url := jrn_arg_str(args[0]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: open expects a store URL string')
	}
	tenant := jrn_arg_str(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: open expects a tenant string')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	mut algo := jrn_map_get(opts, 'hash-algo') or { 'sha2-256' }
	if algo == '' {
		algo = 'sha2-256'
	}
	if algo !in jrn_supported_algos {
		return mk_err(jrn_err_hash_unsupported, 'E_JOURNAL_HASH_UNSUPPORTED: unknown hash-algo "${algo}"')
	}
	read_only := (jrn_map_get(opts, 'read-only') or { 'false' }) == 'true'
	create := (jrn_map_get(opts, 'create') or { 'true' }) != 'false'
	lane := jrn_map_get(opts, 'lane') or { '' }
	if lane !in ['', 'run', 'documents'] {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: lane is "run" or "documents", not `${lane}`')
	}

	// Open the underlying store (gated by store's capability model — CXER0271
	// at the store effect point; mem:// is free). A read-only journal opens the
	// store read-only, and the AT-REST posture keys (#785) ride through to the
	// store open — a journal whose chain is sealed at rest is opened by naming
	// its key here, not by the store-open-then-attach detour.
	mut open_attrs := []cx.Attribute{}
	if read_only {
		open_attrs << cx.Attribute{
			name:  'read-only'
			value: cx.sv_of('true')
		}
	}
	for k in jrn_at_rest_keys {
		if v := jrn_map_get(opts, k) {
			if v != '' {
				open_attrs << cx.Attribute{
					name:  k
					value: cx.sv_of(v)
				}
			}
		}
	}
	// the CLIENT identity of a served backing store (cx-private#1098): a
	// `cx-store+xsp://` URL carries no userinfo, so the journal's attach to a
	// deny-by-default, mutually authenticated store daemon rides the store's
	// own open-opts — xsp-did + xsp-seed-env — forwarded verbatim (the store
	// refuses one without the other).
	for k in jrn_identity_keys {
		if v := jrn_map_get(opts, k) {
			if v != '' {
				open_attrs << cx.Attribute{
					name:  k
					value: cx.sv_of(v)
				}
			}
		}
	}
	for k in jrn_durability_keys {
		if v := jrn_map_get(opts, k) {
			open_attrs << cx.Attribute{
				name:  k
				value: cx.sv_of(v)
			}
		}
	}
	store_res := if open_attrs.len > 0 {
		open_opts := cx.mk_element(cx.Element{
			name:  'map'
			attrs: open_attrs
		})
		store_stdlib_builtin('store-open-opts', [args[0], open_opts]) or {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: ${url}')
		}
	} else {
		store_stdlib_builtin('store-open', [args[0]]) or {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: ${url}')
		}
	}
	// A store-open error (e.g. CXER0271 denial, CXER1100 bad URL) propagates as
	// the failure channel unchanged (§5 — journal adds no capability).
	if is_err_value(store_res) {
		return store_res
	}
	store_id := store_handle_of(store_res) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: store handle missing for ${url}')
	}

	if lane == 'run' {
		if e := jrn_lane_run_check(store_id, url) {
			return e
		}
	}
	mut j := &Journal{
		run_lane:   lane == 'run'
		tenant:     tenant
		hash_algo:  algo
		read_only:  read_only
		is_open:    true
		store_id:   store_id
		owns_store: true
		head_seq:   0
		head_hash:  jrn_genesis_prev
		ecache:     &JrnEntryCache{}
		jmu:        new_jrn_gate()
		named_cap:  jrn_named_cap_on()
		group:        jrn_map_get(opts, 'group') or { '' }
		group_voters: (jrn_map_get(opts, 'group-voters') or { '' }).fields()
		group_read:   jrn_map_get(opts, 'group-read') or { 'replica' }
		placed:       (jrn_map_get(opts, 'placement') or { '' }) == 'true'
	}
	if j.placed {
		// routed per aggregate: the group is set per request (§5.4)
		if j.group == '' {
			j.group = grp_placement_group
		}
		j.place = &GrpPlacement{}
		j.place_voters = j.group_voters.clone()
	}
	if j.group != '' {
		if j.group_read !in ['replica', 'linearizable', 'own-writes'] {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: group-read is replica, linearizable or own-writes, not `${j.group_read}`')
		}
		for f in (jrn_map_get(opts, 'group-at') or { '' }).fields() {
			k := if f.contains('=') { f.all_before_last('=') } else { '' }
			v := if f.contains('=') { f.all_after_last('=') } else { f }
			if v.len == 0 || !v.bytes().all(it.is_digit()) {
				return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: group-at is `<stream>=<seq>` or `<seq>`, space-separated; got `${f}`')
			}
			j.group_at[k] = v.i64()
		}
		if j.group_at.len > 0 && j.group_read == 'replica' {
			j.group_read = 'own-writes'
		}
		if j.group_at.len > 0 && j.group_read == 'linearizable' {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: group-at names a head-set; a linearizable read takes none')
		}
		j.group_wait_ms = jrn_map_get(opts, 'group-wait-ms') or { '' }
		if j.group_wait_ms != '' && !j.group_wait_ms.bytes().all(it.is_digit()) {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: group-wait-ms is a count of milliseconds')
		}
		// a replicated journal's chain lives on its voters: this handle
		// sends appends to the leaseholder and reads through the store
		id := journal_register(j)
		return jrn_handle_element(id, j)
	}
	// Algo-fix check (§4.2): if the partition already records a different algo,
	// reject. Otherwise stamp the algo.
	//
	// #1293: these two reads are where a store FAULT used to become a claim
	// about the chain. '' from an unreachable store read as "fresh partition",
	// so a read-only open SUCCEEDED against a store nobody reached, a
	// create=false open answered CXER4601 "no partition" with no cause chain,
	// and a writable open went on to stamp an algo into that store — which is
	// the filed headline, "journal store rejected the open-time algo stamp",
	// asserting the store answered and refused when it never answered.
	existing_algo, algo_fault := jrn_read_algo_err(store_id, tenant)
	if f := algo_fault {
		return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not read the chain algo for tenant "${tenant}" at ${store_url_redact_userinfo(url)}',
			f)
	}
	// cx-platform-store#175 step 2 (JUDGE 16:15 ET 12-11): a served journal's head is the daemon's
	// (journal-head) — its head alias is refused on the wire once the stream is laned (#188).
	// The algo alias above is not a head or entry alias: the wire reads it on either session.
	served, served_seq, _, served_fault := jrn_served_head(store_id, tenant)
	mut had_head := ''
	mut head_fault := ?cx.Node(none)
	if served {
		had_head = if served_seq > 0 { 'served' } else { '' }
		head_fault = served_fault
	} else {
		alias_head, _, alias_fault := jrn_store_get_alias_err(store_id, jrn_head_alias(tenant))
		had_head = alias_head
		head_fault = alias_fault
	}
	if f := head_fault {
		return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not read the head pointer for tenant "${tenant}" at ${store_url_redact_userinfo(url)}',
			f)
	}
	if existing_algo != '' && existing_algo != algo {
		return mk_err(jrn_err_algo_mismatch, 'E_JOURNAL_ALGO_MISMATCH: chain created with "${existing_algo}", reopened with "${algo}"')
	}
	if had_head == '' && existing_algo == '' && !create {
		return mk_err(jrn_err_not_found, 'E_JOURNAL_NOT_FOUND: no partition for tenant "${tenant}" and create=false')
	}
	if f := jrn_reload(mut j) {
		return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not rehydrate the head for tenant "${tenant}" at ${store_url_redact_userinfo(url)}',
			f)
	}
	if !read_only && existing_algo == '' {
		// The algo stamp failing at OPEN must fail the open (#644): on a remote
		// store this is the first write on the mount — an unreachable/denied
		// store surfaces HERE, loud at boot, never lazily at seq 1.
		if e := jrn_stamp_algo(store_id, tenant, algo) {
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not stamp the chain algo at open for ${store_url_redact_userinfo(url)}',
				e)
		}
	}
	// stream-3 W4 (live modes L134): the adapter-stream declaration rides
	// the stream-7 handle floor — checked once at open.
	if dnode := jrn_map_get_node(opts, 'declare') {
		if e := jrn_declare_adapter_stream(j, dnode) {
			return e
		}
	}
	// Stream 7 (L122/L123): the consistency floor — the declared tokens are
	// validated ONCE here against the surface's advertised guarantee set;
	// an unsatisfiable declaration refuses the open (CXER4990), it never
	// opens degraded.
	cdecl, cerr, cok := cst_read_declared(opts, 'journal:open')
	if !cok {
		return cerr
	}
	if cdecl.len > 0 {
		if e := cst_check_floor(cdecl, 'journal:open', jrn_guarantee_advert(store_id)) {
			return e
		}
		j.declared_consistency = cdecl
	}
	// cx-platform-store#197 P5: the log's unsealed runs start draining at the open
	store_jrun_open_drain(store_id)
	id := journal_register(j)
	return jrn_handle_element(id, j)
}

fn jrn_attach(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: attach expects (store, tenant)')
	}
	store_id := store_handle_of(args[0]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: attach expects an open [store] handle')
	}
	if store_lookup(store_id) == none {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: unknown store handle ${store_id}')
	}
	tenant := jrn_arg_str(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: attach expects a tenant string')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	mut algo := jrn_map_get(opts, 'hash-algo') or { 'sha2-256' }
	if algo == '' {
		algo = 'sha2-256'
	}
	if algo !in jrn_supported_algos {
		return mk_err(jrn_err_hash_unsupported, 'E_JOURNAL_HASH_UNSUPPORTED: unknown hash-algo "${algo}"')
	}
	read_only := (jrn_map_get(opts, 'read-only') or { 'false' }) == 'true'
	// cx-platform-store#175 (ii): lane "run" as at jrn_open
	lane := jrn_map_get(opts, 'lane') or { '' }
	if lane !in ['', 'run', 'documents'] {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: lane is "run" or "documents", not `${lane}`')
	}
	if lane == 'run' {
		if e := jrn_lane_run_check(store_id, 'the attached store') {
			return e
		}
	}
	// #1293, same reasoning as jrn_open: a fault here is not a fresh chain.
	existing_algo, algo_fault := jrn_read_algo_err(store_id, tenant)
	if f := algo_fault {
		return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not read the chain algo for tenant "${tenant}" on attach',
			f)
	}
	if existing_algo != '' && existing_algo != algo {
		return mk_err(jrn_err_algo_mismatch, 'E_JOURNAL_ALGO_MISMATCH: chain "${existing_algo}" vs "${algo}"')
	}
	mut j := &Journal{
		run_lane:   lane == 'run'
		tenant:     tenant
		hash_algo:  algo
		read_only:  read_only
		is_open:    true
		store_id:   store_id
		owns_store: false
		head_seq:   0
		head_hash:  jrn_genesis_prev
		ecache:     &JrnEntryCache{}
		jmu:        new_jrn_gate()
		named_cap:  jrn_named_cap_on()
	}
	if f := jrn_reload(mut j) {
		return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not rehydrate the head for tenant "${tenant}" on attach',
			f)
	}
	if !read_only && existing_algo == '' {
		// Same loud-at-attach contract as jrn_open (#644).
		if e := jrn_stamp_algo(store_id, tenant, algo) {
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: journal store rejected the attach-time algo stamp',
				e)
		}
	}
	// stream-3 W4 (live modes L134): the adapter-stream declaration rides
	// the stream-7 handle floor — attach is the same floor as open.
	if dnode := jrn_map_get_node(opts, 'declare') {
		if e := jrn_declare_adapter_stream(j, dnode) {
			return e
		}
	}
	// Stream 7 (L122/L123): attach is the same consistency floor as open.
	cdecl, cerr, cok := cst_read_declared(opts, 'journal:attach')
	if !cok {
		return cerr
	}
	if cdecl.len > 0 {
		if e := cst_check_floor(cdecl, 'journal:attach', jrn_guarantee_advert(store_id)) {
			return e
		}
		j.declared_consistency = cdecl
	}
	id := journal_register(j)
	return jrn_handle_element(id, j)
}

fn jrn_close(args []cx.Node) ?cx.Node {
	id := jrn_handle_of(args[0]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: close expects a [journal] handle')
	}
	mut j := journal_lookup(id) or {
		// idempotent: an unknown/already-released handle closes to null.
		return jrn_null()
	}
	// cx-platform-store#89: the audit binding's handle — its stream's head
	// read while the store is still open
	audit_stream := audit_bound_stream(id)
	mut audit_head := 0
	if s := audit_stream {
		audit_head = audit_head_of(mut j, s)
	}
	// cx-platform-store#152: the sessions this handle dialed to its group's
	// other voters (one per URL, jrn_group_session) are its own: they go with
	// it, and so does the owed-resolution session kept beside each of them
	if j.is_open {
		for _, p in j.group_peers {
			jrn_group_own_drop(p)
			xcl_hangup(p)
		}
		j.group_peers = map[string]&RemoteBackend{}
	}
	// https://github.com/cx-home/cx-platform-store/issues/220: an entry whose append was told its
	// commit failed is the close's to write; where it cannot, the close says so
	mut held_err := ?cx.Node(none)
	if j.is_open && j.owns_store {
		held := if msh := store_lookup(j.store_id) { msh.append_held } else { false }
		r := store_stdlib_builtin('store-close', [jrn_store_handle(j.store_id)]) or { jrn_null() }
		if held && is_err_value(r) {
			held_err = r
		}
	}
	// the placement journal this handle attached for its routing is its own
	if j.place_open {
		j.place_open = false
		jrn_close([j.place_h]) or {}
	}
	j.is_open = false
	// the binding keeps the closed handle, which the registry lets go below
	if _ := audit_stream {
		audit_note_close(id, audit_head, jrn_handle_element(id, j))
	}
	// cx-platform-store#87: the registry lets it go; a later operation on it
	// still answers CXER4612 (jrn_get_open), a later close null
	journal_release(id)
	// cx-platform-store#161 DESIGN-161 S1: the audit window's kept records of
	// this handle go with it
	audit_keep_drop(id)
	if e := held_err {
		return e
	}
	return jrn_null()
}

// ── append (the single mutating verb) ──────────────────────────────────────

// jrn_append is the PUBLIC append — journal-append and every other writer. It
// can never write a reserved stream (`cx:erasure`, `cx:audit`).
pub fn jrn_append(args []cx.Node) ?cx.Node {
	mut hold := JmuHold{}
	return jrn_append_as(args, false, mut hold)
}

// jrn_append_privileged is the reserved streams' one writer path: the
// erase-subject command's own shred-request record and audit:emit's record.
// The privilege travels WITH THE CALL (store#4): it was a flag set on the shared
// journal HANDLE around the append, so a second thread appending on the same
// handle — a timed-out send still emitting beside its retry — could clear it
// between another call's set and its check and be refused CXER4623.
pub fn jrn_append_privileged(args []cx.Node) ?cx.Node {
	return jrn_append_privileged_x(args, false)
}

// jrn_append_privileged_x — `bare`: JmuHold's
fn jrn_append_privileged_x(args []cx.Node, bare bool) ?cx.Node {
	// cx-platform-store#203: a journal opened with lane "run" on a served session appends the
	// reserved record through the daemon, which holds the stream's head on the lane
	if r := jrn_served_append_privileged(args) {
		return r
	}
	mut hold := JmuHold{
		bare: bare
	}
	return jrn_append_as(args, true, mut hold)
}

// JrnSpec — an append's pure work done before the store's op-lock (#784 S0).
struct JrnSpec {
	ok           bool
	pay_ok       bool
	seq          int
	prev_hash    string
	ts           string
	pay_prep     PutPrep
	payload_addr string
	hash         string
	entry        cx.Node
	entry_prep   PutPrep
	// the sealed heads of the two lineage streams the append advances (its
	// entry's alias, its head alias), read on `lin_st` off the op-lock
	lin_st     &LinStack = unsafe { nil }
	lin_ekey   string
	lin_ehead  i64
	lin_hkey   string
	lin_hhead  i64
	// P7X C4: the hold's other cold answers, read off the lock
	cpre ColdPre
	// cx-platform-store#151 P3: the run lane's speculation (jrn_run_spec; `ok`
	// stays false, so a classic fallback computes its own): the payload's
	// canonical bytes
	run       bool
	run_canon string
}

// jrn_speculate computes, outside the store's op-lock, everything an append
// derives purely from its inputs and the stream's head as read now. A miss
// (no prep, an unhashable entry) answers what it has; the append's locked
// path computes the rest.
fn jrn_speculate(mut j Journal, mut ms MemStore, stream string, event cx.Node, actor string, authority string, opts cx.Node, pre_ok bool, pre PutPrep) JrnSpec {
	sh := jrn_spec_head(mut j, mut ms, stream)
	return jrn_spec_rest(mut j, mut ms, sh, stream, event, actor, authority, opts, pre_ok,
		pre, JrnRunPre{})
}

// JrnSpecHead — the part of an append's speculation made under the store's
// op-lock (jrn_spec_head): the stream's head as refreshed, and the store's
// lineage stack registered for a read off the lock (`lin_read`: the reader
// owes cold_free_read_exit — jrn_spec_rest makes the read and pays it).
struct JrnSpecHead {
	cur_seq  int
	cur_hash string
	ekey     string
	hkey     string
	lst      &LinStack = unsafe { nil }
	lin_read bool
}

// jrn_spec_head — one take of the op-lock (entered again by a caller that
// holds it for the stream's load too, cx-private#2037: one take an append for
// the load and the refresh, not two): the head refresh, and the lineage stack
// registered for the read off the lock.
fn jrn_spec_head(mut j Journal, mut ms MemStore, stream string) JrnSpecHead {
	store_lock_enter(mut ms)
	c1 := c1_on()
	// cx-platform-store#213 C1: a stream this handle has loaded is speculated on from the
	// handle's own head (one lookup of its state) — the append's hold reads the durable head
	// under the lock (the one refresh an append), and a head another handle moved is the
	// speculation's miss, as jrn_spec_head_free's; a stream not loaded yet is read as before
	mut loaded := false
	mut cur_seq := 0
	mut cur_hash := ''
	if c1 {
		if jrn_is_default(stream) {
			loaded = true
			cur_seq = j.head_seq
			cur_hash = j.head_hash
		} else if st := jrn_named_peek(j, stream) {
			loaded = true
			cur_seq = st.head_seq
			cur_hash = st.head_hash
		}
	}
	if !loaded {
		jrn_refresh_head(mut j, stream)
	}
	ap_mark(mut ms, 8)
	if loaded {
	} else if jrn_is_default(stream) {
		cur_seq = j.head_seq
		cur_hash = j.head_hash
	} else {
		st := jrn_named_state(mut j, stream)
		cur_seq = st.head_seq
		cur_hash = st.head_hash
	}
	seq := cur_seq + 1
	mut ekey := ''
	mut hkey := ''
	ap_mark(mut ms, 9)
	mut lst := ms.lin_cold
	mut lin_read := false
	// the two streams' keys are asked of a cold lineage stack alone (no stack: four strings an
	// append built for no reader, cx-platform-store#213)
	if lst != unsafe { nil } && ms.op_lock != unsafe { nil } {
		if c1 {
			// cx-platform-store#213 C1: the keys are built off the lock (jrn_spec_rest), and only
			// for an append whose alias puts advance them — a laned append writes neither alias
			lin_read = cold_free_read_enter()
		} else {
			ekey = store_feed_stream_key('aliases', jrn_entry_alias_s(j.tenant, stream, seq))
			hkey = store_feed_stream_key('aliases', jrn_head_alias_s(j.tenant, stream))
			if ekey !in ms.adv_pos || hkey !in ms.adv_pos {
				lin_read = cold_free_read_enter()
			}
		}
	}
	ap_mark(mut ms, 10)
	store_lock_exit(mut ms)
	return JrnSpecHead{
		cur_seq:  cur_seq
		cur_hash: cur_hash
		ekey:     ekey
		hkey:     hkey
		lst:      lst
		lin_read: lin_read
	}
}

// jrn_spec_rest — the speculation's work with no lock held: the two sealed
// lineage heads, the chain hash, the entry and its prep.
fn jrn_spec_rest(mut j Journal, mut ms MemStore, sh JrnSpecHead, stream string, event cx.Node, actor string, authority string, opts cx.Node, pre_ok bool, pre PutPrep, rp JrnRunPre) JrnSpec {
	mut lm := lap_mark()
	cur_seq := sh.cur_seq
	cur_hash := sh.cur_hash
	seq := cur_seq + 1
	mut ekey := sh.ekey
	mut hkey := sh.hkey
	mut lst := sh.lst
	lin_read := sh.lin_read
	mut ehead := i64(0)
	mut hhead := i64(0)
	ulmemo := store_ulmemo_on()
	mut cpre := ColdPre{}
	// cx-platform-store#213 C1: an append the run lane takes puts no entry or head alias, so
	// the two streams' sealed heads are neither read nor kept for it (lin_keys nil)
	mut lin_keys := lst
	if lin_read {
		if sh.ekey == '' && c1_on() {
			if jrn_run_lane_takes(j, ms, stream, false, event) {
				lin_keys = unsafe { nil }
			} else {
				ekey = store_feed_stream_key('aliases', jrn_entry_alias_s(j.tenant, stream, seq))
				hkey = store_feed_stream_key('aliases', jrn_head_alias_s(j.tenant, stream))
			}
		}
		// the sealed heads of the two streams the append's alias puts advance
		if lin_keys != unsafe { nil } {
			ehead = lst.head(ekey)
			hhead = lst.head(hkey)
		}
		if ulmemo {
			// P7X C4: and the adapter declaration's (jrn_declared_writer)
			cpre.lst = lst
			cpre.lin('aliases/' + live_adapter_decl_alias(j.tenant, if jrn_is_default(stream) {
				''
			} else {
				stream
			}))
		}
		cold_free_read_exit()
	} else {
		lst = unsafe { nil }
		lin_keys = unsafe { nil }
	}
	// cx-platform-store#190: the lane's own conditions first, the stream's kind
	// (jrn_keeps_newest: a take of the write lock on a first touch) only when
	// the lane would take the append — with the lane off the speculation takes
	// no lock it did not take before the lane
	if jrn_run_lane_takes(j, ms, stream, false, event)
		&& !(!jrn_is_default(stream) && jrn_keeps_newest(mut j, stream)) {
		// cx-platform-store#151 P3: an append the run lane will take needs no
		// payload or entry document prep
		return jrn_run_spec(j, mut ms, seq, cur_hash, stream, event, actor, authority, opts,
			rp, JrnSpec{
			lin_st:    lin_keys
			lin_ekey:  ekey
			lin_ehead: ehead
			lin_hkey:  hkey
			lin_hhead: hhead
			cpre:      cpre
		})
	}
	decl := live_adapter_decl_alias(j.tenant, if jrn_is_default(stream) { '' } else { stream })
	lap_at(mut lm, 0)
	pp := if pre_ok {
		pre
	} else {
		store_put_prep(ms, 'store-put-doc', jrn_put_args(j.store_id, event))
	}
	if !pp.ok {
		return JrnSpec{}
	}
	lap_at(mut lm, 1)
	ts := jrn_ts_for(opts, seq)
	lap_at(mut lm, 2)
	// P22X step 2 (CX_2037_LEANAPP=1): the hash and the entry from one attribute list
	mut lean_entry := ?cx.Node(none)
	mut hash := ''
	mut lean_text := ''
	if leanapp_on() {
		if lh, le, lt := jrn_lean_hash_entry_t(j.hash_algo, seq, j.tenant, stream, actor,
			authority, ts, cur_hash, pp.hash)
		{
			hash = lh
			lean_entry = le
			lean_text = lt
		}
	}
	if hash == '' {
		hash = jrn_chain_hash(j.hash_algo, seq, j.tenant, stream, actor, authority, ts, cur_hash,
			pp.hash) or {
			return JrnSpec{
				pay_ok:    true
				pay_prep:  pp
				lin_st:    lin_keys
				lin_ekey:  ekey
				lin_ehead: ehead
				lin_hkey:  hkey
				lin_hhead: hhead
			}
		}
	}
	lap_at(mut lm, 3)
	entry := lean_entry or { jrn_build_entry(seq, j.tenant, stream, actor, authority, ts, cur_hash, hash,
		pp.hash) }
	lap_at(mut lm, 4)
	// P22X step 2 (b): the entry's prep over a pooled hash scratch with the switch on
	// P31X S2: the entry's text written from the chain hash's own (lean_text), its
	// address one SHA-256 of it — no second exactness walk, emission or hash state
	ep := if lean_text != '' {
		lap_entry_prep(ms, entry, lean_text)
	} else if leanapp_on() {
		lap_doc_prep(ms, entry)
	} else {
		store_put_prep(ms, 'store-put-doc', jrn_put_args(j.store_id, entry))
	}
	lap_at(mut lm, 5)
	if ulmemo && cold_pre_refs(ms, mut cpre) {
		// P7X C4: the refs stack's answers the hold asks — the adapter
		// declaration's alias, the two new docs and the entry's new alias
		cpre.alias(decl)
		cpre.alias(jrn_entry_alias_s(j.tenant, stream, seq))
		cpre.doc(pp.hash)
		cpre.doc(ep.hash)
		cold_free_read_exit()
	} else if !ulmemo && apphold_on() && cold_pre_refs(ms, mut cpre) {
		// P27X step 3 (CX_2037_APPHOLD): the declared-writer check's one
		// question of the refs stack — the adapter declaration's alias —
		// answered here, kept for the hold (store_cold_pre_keep)
		cpre.alias(decl)
		cold_free_read_exit()
	}
	lap_at(mut lm, 6)
	lap_count(7)
	// P27X step 2 (CX_2037_APPHOLD): the two puts' object graphs and columns
	// answers, made here — the hold only absorbs them (ap_prep_pre)
	mut pp_h := pp
	mut ep_h := ep
	// P26X (CX_2037_PREANS): the two documents' refs cold-stack answers (the
	// hold's has-root), read here on a stack registered for a read off the lock
	mut kp := ColdKnown{}
	mut ke := ColdKnown{}
	preans := preans_on()
	if preans {
		kp, ke = pa_read_ahead(ms, pp.hash, ep.hash)
	}
	if apphold_on() || preans {
		pp_h = ap_prep_pre(ms, pp, event, kp)
		ep_h = ap_prep_pre(ms, ep, entry, ke)
	}
	return JrnSpec{
		cpre:         cpre
		ok:           ep.ok
		pay_ok:       true
		seq:          seq
		prev_hash:    cur_hash
		ts:           ts
		pay_prep:     pp_h
		payload_addr: pp.hash
		hash:         hash
		entry:        entry
		entry_prep:   ep_h
		lin_st:       lin_keys
		lin_ekey:     ekey
		lin_ehead:    ehead
		lin_hkey:     hkey
		lin_hhead:    hhead
	}
}

fn jrn_prep_if(ok bool, p PutPrep) ?PutPrep {
	if ok {
		return p
	}
	return none
}

// `hold` carries the handle's jmu when the dispatch funnel holds it (else
// nil): the append lets go of it for its group commit's wait
// (cx-platform-store#17) and returns without it — its head advance is left on
// the handle for the next op that holds the jmu (jrn_pend_sweep,
// cx-private#2037 W1), or made at once when nobody holds it.
fn jrn_append_as(args []cx.Node, privileged bool, mut hold JmuHold) ?cx.Node {
	// a served since parked on this process's daemon reads again (cx-platform-store#195)
	defer {
		sxj_append_seen()
	}
	mut held := hold.mu
	cold_stats_arm()
	cold_count(&g_cold_appends)
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append expects (journal, event, attribution)')
	}
	mut j, mut errn, mut ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	if j.group != '' && !privileged {
		return jrn_group_append(mut j, args)
	}
	if j.read_only {
		return mk_err(jrn_err_read_only, 'E_JOURNAL_READ_ONLY: append on a read-only journal')
	}
	event := args[1]
	attribution := args[2]
	actor := jrn_map_get(attribution, 'actor') or { '' }
	authority := jrn_map_get(attribution, 'authority') or { '' }
	if actor == '' || authority == '' {
		return mk_err(jrn_err_attr_invalid, 'E_JOURNAL_ATTRIBUTION_INVALID: append requires non-empty actor + authority (no anonymous appends)')
	}
	// Target stream (§2.1.1): the optional attribution `stream` key; absent/`:default`
	// → the invisible default stream (the flat fields, byte-identical path).
	stream := jrn_map_stream(attribution) or { '' }
	// store.md §10.1 (W1-DUR): the append's own durability level (the store's
	// default when absent); a name that is no level refuses before any write.
	mut commit_level := ?cxstore.Durability(none)
	if dv := jrn_map_get(attribution, 'durability') {
		commit_level = cxstore.durability_parse(dv) or { return store_durability_refusal(dv) }
	}
	if stream == jrn_all_streams {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append — `:all` names every stream of the journal (the source set key), never one stream to write')
	}
	is_def := jrn_is_default(stream)
	// journal.md §3.2 (cx-platform-fabric#5): `keep: "newest"` on the append that
	// creates a named stream makes it keep only its newest entry (§4.5's one
	// exception); any other value, or the default stream, refuses here
	keep := jrn_map_get(attribution, 'keep') or { '' }
	if keep != '' && keep != jrn_keep_newest_kind {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append — keep is "newest" or absent, not "${keep}" (journal.md §3.2)')
	}
	if keep != '' && is_def {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append — the :default stream keeps every entry; keep names a stream created to keep only its newest (journal.md §3.2)')
	}
	// Adapter-stream exclusivity (stream 3 W4, live modes L134): a stream
	// declared with a writer principal refuses appends from any other —
	// the guarantee ladder is void under interleaved writers; a checked
	// posture, enforced HERE at append. (Embedded tier: the actor claim is
	// the ambient process principal; the served tier's session layer is
	// where principals are proven.)
	// (cx-private#2037: the declaration is read below, under the store's
	// op-lock — the read walks the store's aliases, which another stream's
	// append on this handle may be writing)
	// #628: the WHOLE append (head read → entry doc → entry alias → head
	// advance) runs inside the backing store's group-commit scope, which also
	// holds the store's reentrant op-lock — so on a shared root two appenders
	// serialize and the hash chain can never interleave; and the scope's one
	// release flushes the append's four mutations as one durable unit (#614).
	// cx-private#2037: a stream's first touch after a lazy reopen reads its
	// head; a fault there fails the append as it failed the eager open
	mut pre := JrnPreHead{}
	// P25X step 1: the stored-table reads by the append's phase
	g_sfr_phase = 1
	defer {
		g_sfr_phase = 0
	}
	if !is_def {
		if held != unsafe { nil } && jrn_first_touch_warm(mut j, stream, mut held, mut pre) {
			// the jmu was let go for the read: the handle may have been closed
			j, errn, ok = jrn_get_open(args[0])
			if !ok {
				return errn
			}
		}
	}
	mut msh := store_lookup(j.store_id) or {
		if !is_def {
			if f := jrn_named_fault_pre(mut j, stream, pre) {
				return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the head of stream `${stream}` did not read',
					f)
			}
		}
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: backing store is gone')
	}
	tr := fab_trace_on()
	t0 := time.sys_mono_now()
	// P7X S-B (CX_2037_ONETAKE): with the handle's jmu held, the speculation
	// reads the stream's head with no take of the store's op-lock — the
	// handle's own (a loaded stream, the default one) or the one the first
	// touch decoded off the locks (pre) — and the stream is loaded under the
	// append's one hold below; a head that is no longer the stream's there
	// (a sibling handle's append) is the speculation's miss, as before
	mut spec_head := JrnSpecHead{}
	mut head_free := false
	mut built4 := false
	g_sfr_phase = 2
	if held != unsafe { nil } && jrn_onetake_on() {
		spec_head, head_free = jrn_spec_head_free(mut j, msh, stream, pre)
	}
	if !head_free {
		// one take of the store's op-lock for the stream's load and the head
		// refresh of the speculation (cx-private#2037: each take of a lock 64
		// writers want is a hand-over)
		// P27X step 4 (CX_2037_APPHOLD): a stream the handle has not loaded is
		// only READ in this take (jrn_load_reads); its state is built after
		// the take lets the lock go (jrn_load_build)
		ans4 := apphold_on() && !is_def && j.named_lazy && !jrn_named_has(j, stream)
		if !ans4 {
			ap_gap_fire(stream)
		}
		store_lock_enter(mut msh)
		ap_begin(mut msh, 2)
		ap_mark(mut msh, 6)
		if tr {
			s2_journal_census(msh, j)
		}
		g_ap_walk_in = 1
		mut la := JrnLoadAns{}
		if ans4 {
			la = jrn_load_reads(mut j, msh, stream, pre)
			if f := la.fault {
				g_ap_walk_in = 0
				store_lock_exit(mut msh)
				return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the head of stream `${stream}` did not read',
					f)
			}
		} else if !is_def {
			if f := jrn_named_fault_pre(mut j, stream, pre) {
				g_ap_walk_in = 0
				store_lock_exit(mut msh)
				return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the head of stream `${stream}` did not read',
					f)
			}
		}
		g_ap_walk_in = 0
		ap_mark(mut msh, 7)
		if la.found {
			spec_head = jrn_spec_head_ans(mut j, mut msh, stream, la, pre)
		} else {
			// no head of the stream in the store: as before (a new stream)
			spec_head = jrn_spec_head(mut j, mut msh, stream)
		}
		store_lock_exit(mut msh)
		if la.found {
			ap_gap_fire(stream)
			sh4, built := jrn_load_build(mut j, stream, la, pre, spec_head)
			if built {
				spec_head = sh4
				built4 = true
			} else {
				// the head did not parse: the load as before, under a take
				if spec_head.lin_read {
					cold_free_read_exit()
				}
				spec_head = jrn_spec_head(mut j, mut msh, stream)
			}
		}
	}
	// #784 S0: disjoint streams commit in parallel (journal.md §2.1.1). The
	// append's pure work — the payload doc's render/parse/hash, the entry's
	// canonical bytes and chain hash, the entry doc's render/parse/hash — is
	// done HERE, before the store's op-lock, against this stream's head as
	// read now. Under the lock the head is read again: when it, the ts and the
	// payload address are the ones speculated, the precomputed values are used
	// (byte-identical by construction: the same pure functions of the same
	// inputs); otherwise the append computes them under the lock as before.
	spec := jrn_spec_rest(mut j, mut msh, spec_head, stream, event, actor, authority, if args.len > 3 {
		args[3]
	} else {
		cx.mk_element(cx.Element{ name: 'map' })
	}, hold.pay_ok, hold.pay_prep, hold.run_pre)
	g_sfr_phase = 3
	store_flush_hold(mut msh)
	ap_begin(mut msh, 3)
	ap_mark(mut msh, 12)
	mut lm := lap_mark()
	// P7X LOCKTIME steps (CX_COLD_STATS): the append's hold, step by step
	mut tw := if g_wl_stat { time.sys_mono_now() } else { u64(0) }
	if g_wl_stat {
		stdatomic.add_u64(&g_wl_step_holds, 1)
	}
	if head_free && tr {
		s2_journal_census(msh, j)
	}
	if head_free && !is_def {
		// P7X S-B: the stream's load, under the append's one hold
		if g_wl_stat && !pre.ok {
			stdatomic.add_u64(&g_wl_step_nopre, 1)
		}
		if f := jrn_named_fault_pre(mut j, stream, pre) {
			store_flush_release(mut msh) or {}
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the head of stream `${stream}` did not read',
				f)
		}
	}
	if g_wl_stat {
		tw = wl_step(0, tw)
	}
	ap_mark(mut msh, 13)
	lap_at(mut lm, 17)
	if spec.lin_st != unsafe { nil } {
		// what the speculation read of the lineage stack off the lock: the
		// alias puts below advance these streams without walking it again
		store_lin_memo_put(mut msh, spec.lin_st, spec.lin_ekey, spec.lin_ehead)
		store_lin_memo_put(mut msh, spec.lin_st, spec.lin_hkey, spec.lin_hhead)
	}
	ap_mark(mut msh, 14)
	if spec.cpre.st != unsafe { nil } || spec.cpre.lst != unsafe { nil } {
		// P7X C4: and what it read for the hold's other questions
		store_cold_pre_keep(mut msh, spec.cpre)
	}
	ap_mark(mut msh, 15)
	lap_at(mut lm, 18)
	g_ap_walk_in = 2
	dw := jrn_declared_writer_memo(mut j, stream)
	g_ap_walk_in = 0
	if w := dw {
		if actor != w {
			store_flush_release(mut msh) or {}
			return mk_err(live_err_exclusive_writer, 'E_LIVE_EXCLUSIVE_WRITER: stream `${stream}` is an adapter stream with declared writer `${w}` — append by `${actor}` refused (adapter-is-only-client, live modes L134)')
		}
	}
	// Rebase on the DURABLE stream head under the lock — a sibling handle on
	// a shared root may have advanced it past this instance's cache.
	if g_wl_stat {
		tw = wl_step(1, tw)
	}
	ap_mark(mut msh, 16)
	lap_at(mut lm, 19)
	jrn_refresh_head(mut j, stream)
	if built4 {
		// P27X step 4's re-check: the head the hold reads moved past the one
		// the state was built from after the speculation take
		if st4 := jrn_named_peek(j, stream) {
			if st4.head_seq != spec_head.cur_seq {
				stdatomic.add_u64(&g_ap_load_moved, 1)
			}
		}
	}
	ap_mark(mut msh, 17)
	lap_at(mut lm, 20)
	t_head := time.sys_mono_now()
	// Current head/seq of the TARGET stream — the commit lock is per stream, so
	// disjoint streams never contend (§2.1.1).
	mut cur_seq := 0
	mut cur_hash := ''
	if is_def {
		cur_seq = j.head_seq
		cur_hash = j.head_hash
	} else {
		st := jrn_named_state(mut j, stream)
		cur_seq = st.head_seq
		cur_hash = st.head_hash
	}
	// Optimistic-concurrency check (§3.2), per stream: expect-pos must equal
	// the target stream's head_seq. (I5 stream 1 R2 / L84: `expect-pos`
	// is THE position encoding of the ONE CAS vocabulary — the former
	// `expect-prev-seq` spelling retired cutover-first.)
	if jrn_map_has(attribution, 'expect-pos') {
		expect := jrn_map_get_int(attribution, 'expect-pos') or { -1 }
		if expect != cur_seq {
			store_flush_release(mut msh) or {}
			return mk_err(jrn_err_stale_tail, 'E_JOURNAL_STALE_TAIL: expected head-seq ${expect}, was ${cur_seq}')
		}
	}
	// a stream's kind is chosen by the append that creates it (journal.md §3.2)
	kept := !is_def && ((keep != '' && cur_seq == 0) || jrn_keeps_newest(mut j, stream))
	if keep != '' && cur_seq == 0 && store_remote_active(msh) {
		store_flush_release(mut msh) or {}
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append — a stream that keeps only its newest entry drops entries where its store lives; open it on that store, not over a remote mount (journal.md §3.2)')
	}
	if keep != '' && cur_seq > 0 && !kept {
		store_flush_release(mut msh) or {}
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append — stream `${stream}` exists and keeps every entry; a stream keeps only its newest entry only when the append that creates it says so (journal.md §3.2)')
	}
	// Reject an unserializable event defensively: rendering must succeed.
	seq := cur_seq + 1
	prev_hash := cur_hash
	ts := jrn_ts_for(if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{ name: 'map' }) },
		seq)
	// Stream 20 (erasure_compliance §3): a subject-bearing payload's nonce
	// must not be derivable from journal coordinates — byte-equality with any
	// coordinate refuses. (Presence, length, and the sealed subject-key put
	// are enforced by the store's subject arm when the payload doc lands
	// below; only THIS site knows the coordinates.)
	if subj := store_subject_attr(event) {
		if nonce := store_nonce_attr(event) {
			if nonce == '${seq}' || nonce == ts || nonce == prev_hash || nonce == stream
				|| nonce == j.tenant || nonce == actor || nonce == authority
				|| nonce == subj {
				store_flush_release(mut msh) or {}
				return mk_err('cx-err:CXER4619', 'E_ERASURE_NONCE_REQUIRED: nonce equals a journal coordinate — a derivable nonce is recomputable by the adversary the oracle defense exists to defeat (erasure_compliance §3)')
			}
		}
	}
	// Stream 20 (erasure_compliance §8): the reserved hold-stream accepts
	// ONLY well-formed SIGNED [legal-hold] claims — write-time enforcement
	// (entries are immutable; a malformed hold recorded once would poison
	// the fail-closed load forever, and an unsigned hold binds nothing).
	if stream == jrn_hold_stream {
		jrn_hold_parse(event) or {
			store_flush_release(mut msh) or {}
			return mk_err(jrn_err_hold_invalid, 'E_ERASURE_HOLD_INVALID: ${err.msg()} — the ${jrn_hold_stream} stream records only well-formed signed [legal-hold] claims (erasure_compliance §8)')
		}
	}
	// Stream 20 (erasure_compliance §7): the reserved erasure stream records
	// ONLY the erase-subject command's own shred-request entries — a
	// hand-authored record would forge the M29 read-time evidence basis (and
	// the durable dedup record). Same write-time posture as the hold stream.
	if stream == jrn_erase_stream && !privileged {
		store_flush_release(mut msh) or {}
		return mk_err(jrn_err_erasure_reserved, 'E_ERASURE_RECORD_RESERVED: the ${jrn_erase_stream} stream records only erase-subject command records journaled by the command itself — a hand-authored erasure record would forge the M29 evidence basis (erasure_compliance §7); use [$journal:erase-subject]')
	}
	// §2.11 (RULED: 1422-b, issue #1422): the reserved AUDIT stream records
	// only what `audit:emit` journals through its own privileged append —
	// the same posture, and the same scope flag, the erasure stream has
	// carried since stream 20. A hand-authored row on the sink would forge
	// the evidence basis `audit.md` §3.3 exists to produce, permanently,
	// because entries are immutable; so the forgery is made unrepresentable
	// rather than merely reportable. journal validates NOTHING ELSE about
	// the entry: the record's own shape, bounds and vocabulary are audit's,
	// checked before this append is ever reached (§2.3's envelope rule).
	if stream == audit_default_stream && !privileged {
		store_flush_release(mut msh) or {}
		return mk_err(jrn_err_audit_reserved, 'E_AUDIT_RECORD_RESERVED: the ${audit_default_stream} stream records only the audit records `audit:emit` journals through its own privileged append — a hand-authored row would forge the evidence basis and entries are immutable (journal.md §2.11, RULED: 1422-b); use [$audit:emit]')
	}
	// cx-platform-store#151 P3: the run lane (journal_run.v) — the append is one
	// frame of its commit's run record, no payload / entry document and no
	// entry alias; none: it keeps the classic form below
	if jrn_run_lane_takes(j, msh, stream, kept, event) {
		if r := jrn_run_append_as(mut j, mut msh, mut hold, stream, seq, actor, authority,
			ts, prev_hash, event, commit_level, spec, privileged)
		{
			return r
		}
	}
	// I1 row 11 (#720/L184): the payload is stored as its OWN doc first;
	// the entry preimage covers its Tier-1 tagged ADDRESS. Same
	// group-commit scope — the payload doc, entry doc, and head advance
	// flush as one durable unit.
	// journal.md §3.2: on a stream that keeps only its newest entry the
	// payload rides inside the entry doc (its address is the one a put would
	// give it, so the chain hash is unchanged), and dropping the entry drops
	// it — a separate payload doc may be shared with other entries (§2.2)
	mut inline := false
	mut payload_addr := ''
	mut pay_err := ?cx.Node(none)
	if kept {
		if _ := store_subject_attr(event) {
			store_flush_release(mut msh) or {}
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append — stream `${stream}` keeps only its newest entry, and a payload naming a data subject needs a payload doc of its own to be shredded (journal.md §3.2, §2.11)')
		}
		pp := store_put_prep(msh, 'store-put-doc', jrn_put_args(j.store_id, event))
		if pp.ok && pp.hash != '' {
			payload_addr = pp.hash
			inline = true
		}
	}
	ap_mark(mut msh, 18)
	if !inline {
		payload_addr, pay_err = jrn_store_put_doc_prep_err(j.store_id, event, jrn_prep_if(spec.pay_ok,
			spec.pay_prep))
	}
	// https://github.com/cx-home/cx-platform-fabric/issues/36 L1: an event over the run lane's bound
	// keeps its serialized byte count, which the node lane's text already is
	if !inline && spec.pay_ok && spec.pay_prep.lane && payload_addr != ''
		&& payload_addr == spec.pay_prep.hash && spec.pay_prep.canonical.len > jrn_run_payload_max {
		msh.pay_bytes[payload_addr] = i64(spec.pay_prep.canonical.len)
	}
	if payload_addr == '' {
		store_flush_release(mut msh) or {}
		if pe := pay_err {
			if pe.is_element() {
				return pe
			}
		}
		return mk_err(jrn_err_event_unser, 'E_JOURNAL_EVENT_UNSERIALIZABLE: cannot store event payload at seq ${seq}')
	}
	if g_wl_stat {
		tw = wl_step(2, tw)
	}
	ap_mark(mut msh, 19)
	hit := !inline && spec.ok && spec.seq == seq && spec.prev_hash == prev_hash && spec.ts == ts
		&& spec.payload_addr == payload_addr
	if g_wl_stat && !hit {
		stdatomic.add_u64(&g_wl_step_miss, 1)
	}
	mut hash := spec.hash
	mut entry := spec.entry
	if !hit {
		hash = jrn_chain_hash(j.hash_algo, seq, j.tenant, stream, actor, authority, ts,
			prev_hash, payload_addr) or {
			store_flush_release(mut msh) or {}
			return mk_err(jrn_err_event_unser, 'E_JOURNAL_EVENT_UNSERIALIZABLE: cannot hash event at seq ${seq}')
		}
		entry = jrn_build_entry(seq, j.tenant, stream, actor, authority, ts, prev_hash,
			hash, payload_addr)
	}
	// cx-platform-store#181 step 2: the payload's address is erased in the documents mode —
	// the entry carries its erasure count (the entry prep no longer fits it)
	mut hit2 := hit
	if g_jrun_erased_n > 0 {
		if gen := jrun_docs_gen_some(j.store_id, payload_addr) {
			entry = jrn_entry_with_gen(entry, gen)
			hit2 = false
		}
	}
	stored := if inline { jrn_entry_with_inline(entry, event) } else { entry }
	t_hashed := time.sys_mono_now()
	if g_wl_stat {
		tw = wl_step(3, tw)
	}
	ap_mark(mut msh, 20)
	// Persist the entry doc + advance the (per-stream) head alias.
	dhash, put_err := jrn_store_put_doc_prep_err(j.store_id, stored, jrn_prep_if(hit2, spec.entry_prep))
	if dhash == '' {
		store_flush_release(mut msh) or {}
		// Surface the CAUSE (#644): a capability denial / auth rejection /
		// transport failure on a remote mount was masked by this message and
		// indistinguishable from a local disk fault.
		if pe := put_err {
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not persist entry at seq ${seq}',
				pe)
		}
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not persist entry at seq ${seq}')
	}
	t_put := time.sys_mono_now()
	if g_wl_stat {
		tw = wl_step(4, tw)
	}
	ap_mark(mut msh, 21)
	// Chain-pointer writes FAIL the append loudly (#644): on a remote store
	// these are wire ops; a swallowed failure would leave the entry durable
	// but unreachable (entry alias) or the head un-advanced — a chain that
	// reads shorter than its entries. The err carries the real cause
	// (auth/transport/refusal), not a generic mask.
	if e := jrn_store_set_alias(j.store_id, jrn_entry_alias_s(j.tenant, stream, seq),
		dhash)
	{
		store_flush_release(mut msh) or {}
		return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: entry pointer write failed at seq ${seq}',
			e)
	}
	ap_mark(mut msh, 22)
	// cx-platform-store#15: the head alias names the ENTRY doc just written —
	// it carries seq= and hash=, the two attributes every head reader takes
	// (jrn_get_meta_doc, jrn_reload_named) — instead of a fresh [journal-head]
	// doc per append, which left one superseded doc per entry live in the
	// store's refs for ever (a third of a journal's docs, a fifth of its
	// manifest). A store written before reads its [journal-head] doc the same.
	// a pinned stream (§5.4) holds this entry already, and maybe more past it
	mut durable_seq := 0
	if jrn_pinned(j, stream) {
		durable_seq, _ = jrn_durable_head(j, stream)
	}
	if durable_seq < seq {
		if e := jrn_store_set_alias(j.store_id, jrn_head_alias_s(j.tenant, stream), dhash) {
			store_flush_release(mut msh) or {}
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: head advance failed at seq ${seq}',
				e)
		}
	}
	t_alias := time.sys_mono_now()
	if g_wl_stat {
		tw = wl_step(5, tw)
		msh.wl_mark = tw // the tail (index, staging, release) ends at the lock's exit
	}
	ap_mark(mut msh, 23)
	// journal.md §3.2: a stream created to keep only its newest entry records
	// its kind on its first append, and every later append drops the entry
	// before it — pointer and entry doc — in this same store batch
	if kept {
		if e := jrn_keep_drop(mut j, stream, seq, prev_hash, keep != '' && seq == 1) {
			store_flush_release(mut msh) or {}
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the dropped entry before seq ${seq} could not be removed',
				e)
		}
	}
	if !is_def && seq == 1 {
		// Record the stream in the persisted index on its genesis so a later
		// reattach (file://) can repopulate it (§2.1.1, jrn_reload_named) —
		// inside the scope, so the index rides the same durable release.
		if e := jrn_index_stream(j.store_id, j.tenant, stream) {
			store_flush_release(mut msh) or {}
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: stream index write failed at seq ${seq}',
				e)
		}
	}
	// The append is durable only when the scope's release lands (#614) — the
	// receipt below must not be returned on a failed flush.
	// #784 S0: the release waits on the store's group commit — the append's
	// mutations are staged under the op-lock above; the fsync is shared with
	// every append staged meanwhile, on any stream (journal.md §2.1.1).
	if cl := commit_level {
		msh.next_level = cl
		msh.next_set = true
	}
	// cx-platform-store#17: the entry is staged and the store's op-lock is let
	// go inside the release; the handle's jmu is let go for the wait too, so
	// another thread appending on this handle stages meanwhile and the one
	// flush covers both. It chains on this entry (the head alias it reads under
	// the op-lock names it), exactly as a sibling handle on the root does.
	mut pend := &JrnPend(unsafe { nil })
	mut gate := hold.gate
	if held != unsafe { nil } {
		pend = &JrnPend{
			stream: stream
			is_def: is_def
			seq:    seq
			hash:   hash
			dhash:  dhash
		}
		// owed to the stream's lock: its next holder applies it
		hold.stripe.pend << pend
		jmu_hold_release(mut hold)
	}
	msh.append_commit = msh.backend == 'file' || store_columnar_is_local(msh)
	store_flush_release_gc(mut msh) or {
		if pend != unsafe { nil } {
			stdatomic.store_u64(&pend.state, 2)
		}
		return jrn_append_held_err(mut msh, seq, err.msg())
	}
	// Advance the in-process head (the linearized commit) on the target stream,
	// forward only: a later append on this handle may have advanced it while
	// this one waited for its flush.
	// #1246: the entry text is NOT kept here. It was just rendered by the
	// store's put-doc and is durable at its content address, reachable by the
	// entry alias — a second render into a per-handle []string bought nothing
	// a store read cannot answer, and grew for the life of the handle.
	if pend != unsafe { nil } {
		// cx-private#2037 W1 (W=64): the 64 writers a flush answers each took
		// the jmu again here, one behind the other, before any could append
		// again. The advance is owed to the handle instead: made now when the
		// jmu is free, else by the op that holds it next, as it takes it.
		stdatomic.store_u64(&pend.state, 1)
		if gate.try_rlock() {
			if held.try_lock() {
				stdatomic.add_u64(&g_jrn_jmu_takes, 1)
				jrn_pend_sweep_list(mut j, mut hold.stripe.pend)
				held.unlock()
			}
			gate.runlock()
		}
	} else if is_def {
		if seq > j.head_seq {
			j.head_seq = seq
			j.head_hash = hash
			// the head alias names this entry's doc (set above): the cache covers it
			jrn_seen_put(mut j, jrn_head_alias_s(j.tenant, stream), dhash + '|' + hash)
		}
	} else {
		mut st := jrn_named_state(mut j, stream)
		if seq > st.head_seq {
			st.head_seq = seq
			st.head_hash = hash
			jrn_seen_put(mut j, jrn_head_alias_s(j.tenant, stream), dhash + '|' + hash)
		}
	}
	if tr {
		t_done := time.sys_mono_now()
		eprintln('[fab-trace side=journal step=append stream=${stream} seq=${seq} spec=${hit} head-us=${(t_head - t0) / 1000} hash-us=${(t_hashed - t_head) / 1000} put-us=${(t_put - t_hashed) / 1000} alias-us=${(t_alias - t_put) / 1000} tail-us=${(t_done - t_alias) / 1000} total-us=${(t_done - t0) / 1000}]')
	}
	// The RETURN surface presents the hydrated view (event child attached
	// — the same shape read/fold present); only the PERSISTED entry is
	// address-only (I1 row 11).
	if entry.is_element() {
		mut ret := *entry.element()
		ret.items << cx.mk_element(cx.Element{
			name:  'event'
			items: [event]
		})
		return cx.mk_element(ret)
	}
	return entry
}

// ── append-all (cx-platform-store#151 P2: the page is ONE commit) ───────────

// a batch's bound, as put-docs': past it the call refuses — it is never split
// silently, since a split would not be all or nothing
const jrn_append_all_max = 65536

// JrnAllItem — one event of an append-all, as it is staged: its seq and ts, all the run
// lane reads (https://github.com/cx-home/cx-platform-store/issues/197 S2: 24 B a record,
// the classic form's own coordinates in JrnAllCls)
struct JrnAllItem {
mut:
	seq int
	ts  string
}

// JrnAllCls — what the classic form of an append-all makes of an event as it stages it
struct JrnAllCls {
mut:
	payload string
	hash    string
	entry   cx.Node
	dhash   string
}

// jrn_all_items — the items of an append-all of n events after cur_seq: seq and ts, the
// synthetic ts written into blocks of at most 8 KB (21 bytes a record, no allocation of
// its own), the clock's fixed ts shared
fn jrn_all_items(opts cx.Node, cur_seq int, n int) []JrnAllItem {
	mut items := []JrnAllItem{len: n}
	if fixed := jrn_map_get(opts, 'clock') {
		if fixed != '' {
			for i in 0 .. n {
				items[i] = JrnAllItem{
					seq: cur_seq + i + 1
					ts:  fixed
				}
			}
			return items
		}
	}
	mut blk := unsafe { &u8(nil) }
	mut left := 0
	for i in 0 .. n {
		seq := cur_seq + i + 1
		if left == 0 {
			c := if n - i < 390 { n - i } else { 390 }
			blk = unsafe { malloc_noscan(c * 21) }
			left = c
		}
		ts := jrn_ts_utc_at(blk, i64(seq)) or { jrn_ts_utc(i64(seq)) }
		if ts.str == blk {
			blk = unsafe { blk + 21 }
			left--
		}
		items[i] = JrnAllItem{
			seq: seq
			ts:  ts
		}
	}
	return items
}

// jrn_all_args answers append-all's arguments with its options out of their rest sequence. The
// def takes them as `*$opts` (cx-platform-store#219: a defaulted parameter costs a call two
// steps), so they arrive as one sequence: none of them is a call without options, one is the
// options map, more are refused as an argument past a parameter list is. A direct call's own
// map, or no fourth argument, passes unchanged.
fn jrn_all_args(args []cx.Node) ![]cx.Node {
	if args.len != 4 || !args[3].is_element() || args[3].element().name != code.seq_marker_name {
		return args
	}
	rest := args[3].element().items
	if rest.len > 1 {
		return error('too many positional arguments: ${3 + rest.len} given, 4 positional parameter(s)')
	}
	mut out := args[..3].clone()
	out << rest
	return out
}

// jrn_append_all — `$journal:append-all $j $events $attribution`: the events
// appended in order to one stream as ONE commit. Every entry's seq, ts,
// prev-hash, payload address and chain hash are exactly those N appends in
// order would give (the same functions of the same values); the commit is all
// or nothing: every refusal a single append makes before it stages is made for
// every event before anything stages, a store refusal while staging puts the
// in-memory state back (the batch's new docs and entry pointers go) and
// answers it, and a failed flush does the same. The entries ride one store
// flush hold, so the outermost release writes them as one log write and makes
// the device flushes of one commit at the attribution's `durability`; the head
// alias is set once, to the last entry. The handle's jmu is held whole for the
// call (the dispatch funnel takes it whole for every verb but append).
//
// A handle of a replication group or a placement, a store mounted over the
// wire and a stream that keeps only its newest entry are refused: their
// append is not one local commit (journal.md §3.2).
fn jrn_append_all(args []cx.Node) ?cx.Node {
	return jrn_append_all_rid(args, '', '')
}

// jrn_append_all_rid is jrn_append_all that also records, in the batch's own commit, the alias
// `rid_key` = `rid_val <first seq> <count> <stream hex>` when rid_key is not '' — the XSP
// daemon's request-id window for a served append-all (cx-platform-store#175,
// store_xsp_journal.v): a resend of a page it committed is answered from it, never appended
// twice, and the record is no second durable write.
fn jrn_append_all_rid(args []cx.Node, rid_key string, rid_val string) ?cx.Node {
	return jrn_append_all_rid_as(args, rid_key, rid_val, false)
}

// jrn_append_all_rid_as — jrn_append_all_rid; `audit` true is the daemon's answer to a served
// privileged append (sxj_append_all_locked, reserved="audit", cx-platform-store#203): the page
// may then write the reserved `cx:audit` stream, and only that one (cx:erasure still refuses)
fn jrn_append_all_rid_as(args []cx.Node, rid_key string, rid_val string, audit bool) ?cx.Node {
	// cx-platform-store#197: `$opts` `answer: "last"` — the call answers a sequence of the
	// batch's last entry alone (byte-equal to the last of the whole answer); "all" (the
	// default) answers every entry. The run lane then builds only that entry; any other path
	// (the classic form, an older daemon's whole answer) is cut to it here.
	mut last_only := false
	if args.len > 3 {
		if a := jrn_map_get(args[3], 'answer') {
			match a {
				'last' { last_only = true }
				'all' {}
				else {
					return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append-all — answer: "${a}"; the answer is "all" (every entry, the default) or "last" (the last entry alone)')
				}
			}
		}
	}
	r := jrn_append_all_page(args, rid_key, rid_val, audit, last_only)?
	if last_only && !is_err_value(r) && r.is_element() && r.element().name == code.seq_marker_name
		&& r.element().items.len > 1 {
		return jrn_seq([r.element().items.last()])
	}
	return r
}

// jrn_append_all_page — jrn_append_all_rid_as's page; `last_only`: the run lane builds the
// answer's last entry alone (the caller cuts every other answer to it)
fn jrn_append_all_page(args []cx.Node, rid_key string, rid_val string, audit bool, last_only bool) ?cx.Node {
	defer {
		sxj_append_seen()
	}
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append-all expects (journal, events, attribution)')
	}
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	if j.read_only {
		return mk_err(jrn_err_read_only, 'E_JOURNAL_READ_ONLY: append-all on a read-only journal')
	}
	if j.group != '' || j.placed {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append-all — this handle appends through a replication group or a placement, where an append is a request to the group, not one local commit; use append')
	}
	events := store_seq_items(args[1])
	if events.len > jrn_append_all_max {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append-all — ${events.len} events; a batch holds at most ${jrn_append_all_max} (it is never split: a split would not be all or nothing)')
	}
	attribution := args[2]
	actor := jrn_map_get(attribution, 'actor') or { '' }
	authority := jrn_map_get(attribution, 'authority') or { '' }
	if actor == '' || authority == '' {
		return mk_err(jrn_err_attr_invalid, 'E_JOURNAL_ATTRIBUTION_INVALID: append-all requires non-empty actor + authority (no anonymous appends)')
	}
	stream := jrn_map_stream(attribution) or { '' }
	mut commit_level := ?cxstore.Durability(none)
	if dv := jrn_map_get(attribution, 'durability') {
		commit_level = cxstore.durability_parse(dv) or { return store_durability_refusal(dv) }
	}
	if stream == jrn_all_streams {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append-all — `:all` names every stream of the journal (the source set key), never one stream to write')
	}
	if stream == jrn_erase_stream {
		return mk_err(jrn_err_erasure_reserved, 'E_ERASURE_RECORD_RESERVED: the ${jrn_erase_stream} stream records only erase-subject command records journaled by the command itself — a hand-authored erasure record would forge the M29 evidence basis (erasure_compliance §7); use [$journal:erase-subject]')
	}
	if stream == audit_default_stream && !audit {
		return mk_err(jrn_err_audit_reserved, 'E_AUDIT_RECORD_RESERVED: the ${audit_default_stream} stream records only the audit records `audit:emit` journals through its own privileged append — a hand-authored row would forge the evidence basis and entries are immutable (journal.md §2.11, RULED: 1422-b); use [$audit:emit]')
	}
	if (jrn_map_get(attribution, 'keep') or { '' }) != '' {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append-all — keep: a stream that keeps only its newest entry is created by append (journal.md §3.2)')
	}
	is_def := jrn_is_default(stream)
	opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	mut msh := store_lookup(j.store_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: backing store is gone')
	}
	if store_remote_active(msh) {
		// cx-platform-store#175: a daemon on the XSP store profile that confirmed the
		// store-journal-append feature runs the page itself, as ONE request; every other wire
		// keeps the refusal (a write there is a request of its own)
		if r := jrn_append_all_xsp(j, msh, args[1], attribution, opts, args.len > 3) {
			return r
		}
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append-all — the journal\'s store is mounted over the wire, where each write is a request of its own; use append')
	}
	// https://github.com/cx-home/v/issues/125 S1b-S: the first page starts the store's append
	// session, paced at the collector headroom floor until its last close (store_jrn_gc_floor.v).
	// S1c-S: a batch of no events starts none. The hold is taken here, before the render, not after
	// the empty-batch check: taken there, the row's 258 collections at 768,000 fell in append-all
	// rather than the build and cost 28 ms (bar 1 443.5 against 417.4 ms here, box-p p4m-t3)
	if events.len > 0 {
		store_jrn_gc_floor_hold(mut msh)
	}
	// the events' own render and hash, before the store's op-lock (as the
	// dispatch funnel does for an append): an event that does not render
	// refuses the batch before anything stages
	// cx-platform-store#151 P3b: a batch the run lane takes whole needs no
	// payload document prep (journal_run.v, jrn_run_all_payloads)
	lane_pays := jrn_run_all_payloads(mut j, msh, stream, events)
	// and none is reserved for it (https://github.com/cx-home/v/issues/125 V10: 88 bytes an event)
	mut preps := []PutPrep{cap: if lane_pays.len > 0 { 0 } else { events.len }}
	stdatomic.add_u64(&g_jrn_all_prep_b, preps.cap * int(sizeof(PutPrep)))
	for i, ev in events {
		if lane_pays.len > 0 {
			break
		}
		// (the single append's preps: a pooled hash scratch, the object graph
		// built here for the hold to absorb — cx-private#2037 P22X, P27X)
		pp := if leanapp_on() {
			lap_doc_prep(msh, ev)
		} else {
			store_put_prep(msh, 'store-put-doc', jrn_put_args(j.store_id, ev))
		}
		if !pp.ok {
			return mk_err(jrn_err_event_unser, 'E_JOURNAL_EVENT_UNSERIALIZABLE: append-all — event ${i} does not render (nothing of the batch was written)')
		}
		preps << if apphold_on() { ap_prep_pre(msh, pp, ev, ColdKnown{}) } else { pp }
	}
	store_flush_hold(mut msh)
	if !is_def {
		if f := jrn_named_fault_pre(mut j, stream, JrnPreHead{}) {
			store_flush_release(mut msh) or {}
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the head of stream `${stream}` did not read',
				f)
		}
	}
	if w := jrn_declared_writer_memo(mut j, stream) {
		if actor != w {
			store_flush_release(mut msh) or {}
			return mk_err(live_err_exclusive_writer, 'E_LIVE_EXCLUSIVE_WRITER: stream `${stream}` is an adapter stream with declared writer `${w}` — append by `${actor}` refused (adapter-is-only-client, live modes L134)')
		}
	}
	// the DURABLE stream head under the hold (a sibling handle may have moved it)
	jrn_refresh_head(mut j, stream)
	mut cur_seq := 0
	mut cur_hash := ''
	if is_def {
		cur_seq = j.head_seq
		cur_hash = j.head_hash
	} else {
		st := jrn_named_state(mut j, stream)
		cur_seq = st.head_seq
		cur_hash = st.head_hash
	}
	if jrn_map_has(attribution, 'expect-pos') {
		expect := jrn_map_get_int(attribution, 'expect-pos') or { -1 }
		if expect != cur_seq {
			store_flush_release(mut msh) or {}
			return mk_err(jrn_err_stale_tail, 'E_JOURNAL_STALE_TAIL: expected head-seq ${expect}, was ${cur_seq}')
		}
	}
	if !is_def && cur_seq > 0 && jrn_keeps_newest(mut j, stream) {
		store_flush_release(mut msh) or {}
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: append-all — stream `${stream}` keeps only its newest entry; a batch of entries is appended to a stream that keeps every entry (journal.md §3.2); use append')
	}
	if events.len == 0 {
		store_flush_release(mut msh) or {}
		return jrn_seq([]cx.Node{})
	}
	// ── every refusal a single append makes before it stages, for every event
	items := jrn_all_items(opts, cur_seq, events.len)
	for i, ev in events {
		seq := items[i].seq
		ts := items[i].ts
		if subj := store_subject_attr(ev) {
			if nonce := store_nonce_attr(ev) {
				// the coordinates the event's entry will carry: its prev-hash
				// is known only after the event before it is hashed, so it is
				// checked as that hash is made (below)
				if nonce == '${seq}' || nonce == ts || nonce == stream || nonce == j.tenant
					|| nonce == actor || nonce == authority || nonce == subj
					|| (i == 0 && nonce == cur_hash) {
					store_flush_release(mut msh) or {}
					return mk_err('cx-err:CXER4619', 'E_ERASURE_NONCE_REQUIRED: event ${i}: nonce equals a journal coordinate — a derivable nonce is recomputable by the adversary the oracle defense exists to defeat (erasure_compliance §3)')
				}
			}
		}
		if stream == jrn_hold_stream {
			jrn_hold_parse(ev) or {
				store_flush_release(mut msh) or {}
				return mk_err(jrn_err_hold_invalid, 'E_ERASURE_HOLD_INVALID: event ${i}: ${err.msg()} — the ${jrn_hold_stream} stream records only well-formed signed [legal-hold] claims (erasure_compliance §8)')
			}
		}
	}
	// cx-platform-store#151 P3b: the run lane (journal_run.v) — the batch is N
	// frames of one run record, one head document and one head alias; none:
	// nothing was staged, and the batch keeps the classic form below
	if lane_pays.len > 0 {
		if r := jrn_run_append_all(mut j, mut msh, stream, is_def, cur_seq, cur_hash, actor,
			authority, events, items, lane_pays, commit_level, rid_key, rid_val, last_only)
		{
			return r
		}
		for i, ev in events {
			pp := if leanapp_on() {
				lap_doc_prep(msh, ev)
			} else {
				store_put_prep(msh, 'store-put-doc', jrn_put_args(j.store_id, ev))
			}
			if !pp.ok {
				store_flush_release(mut msh) or {}
				return mk_err(jrn_err_event_unser, 'E_JOURNAL_EVENT_UNSERIALIZABLE: append-all — event ${i} does not render (nothing of the batch was written)')
			}
			preps << if apphold_on() { ap_prep_pre(msh, pp, ev, ColdKnown{}) } else { pp }
		}
	}
	// ── stage: the payload docs, then the chain, the entry docs and pointers
	outermost := msh.flush_hold == 1
	held0 := msh.held_recs.len
	dirty0 := msh.flush_dirty
	mut undo_docs := []string{}
	mut undo_aliases := []StoreAliasUndo{}
	mut refusal := ?cx.Node(none)
	mut prev := cur_hash
	mut cls := []JrnAllCls{len: items.len}
	for i, ev in events {
		present := store_doc_present(msh, preps[i].hash)
		addr, pe := jrn_store_put_doc_prep_err(j.store_id, ev, preps[i])
		if addr == '' {
			refusal = if p := pe {
				if p.is_element() {
					p
				} else {
					mk_err(jrn_err_event_unser, 'E_JOURNAL_EVENT_UNSERIALIZABLE: cannot store event payload at seq ${items[i].seq}')
				}
			} else {
				mk_err(jrn_err_event_unser, 'E_JOURNAL_EVENT_UNSERIALIZABLE: cannot store event payload at seq ${items[i].seq}')
			}
			break
		}
		if !present && addr !in undo_docs {
			undo_docs << addr
		}
		if i > 0 {
			if nonce := store_nonce_attr(ev) {
				if _ := store_subject_attr(ev) {
					if nonce == prev {
						refusal = mk_err('cx-err:CXER4619', 'E_ERASURE_NONCE_REQUIRED: event ${i}: nonce equals a journal coordinate — a derivable nonce is recomputable by the adversary the oracle defense exists to defeat (erasure_compliance §3)')
						break
					}
				}
			}
		}
		item := items[i]
		// the chain hash and the entry as the single append makes them: from
		// one attribute list, the entry's address one hash of the chain
		// hash's own text (P22X step 2, P31X S2)
		mut hash := ''
		mut entry := jrn_null()
		mut ep := PutPrep{}
		if leanapp_on() {
			if lh, le, lt := jrn_lean_hash_entry_t(j.hash_algo, item.seq, j.tenant, stream,
				actor, authority, item.ts, prev, addr)
			{
				hash = lh
				entry = le
				ep = lap_entry_prep(msh, le, lt)
			}
		}
		if hash == '' {
			hash = jrn_chain_hash(j.hash_algo, item.seq, j.tenant, stream, actor, authority,
				item.ts, prev, addr) or {
				refusal = mk_err(jrn_err_event_unser, 'E_JOURNAL_EVENT_UNSERIALIZABLE: cannot hash event at seq ${item.seq}')
				break
			}
			entry = jrn_build_entry(item.seq, j.tenant, stream, actor, authority, item.ts, prev,
				hash, addr)
			ep = store_put_prep(msh, 'store-put-doc', jrn_put_args(j.store_id, entry))
		}
		// cx-platform-store#181 step 2: an erased address's entry carries its erasure count
		if g_jrun_erased_n > 0 {
			if gen := jrun_docs_gen_some(j.store_id, addr) {
				entry = jrn_entry_with_gen(entry, gen)
				ep = store_put_prep(msh, 'store-put-doc', jrn_put_args(j.store_id, entry))
			}
		}
		if ep.ok && apphold_on() {
			ep = ap_prep_pre(msh, ep, entry, ColdKnown{})
		}
		dhash, put_err := jrn_store_put_doc_prep_err(j.store_id, entry, jrn_prep_if(ep.ok,
			ep))
		if dhash == '' {
			refusal = if p := put_err {
				jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not persist entry at seq ${item.seq}',
					p)
			} else {
				mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not persist entry at seq ${item.seq}')
			}
			break
		}
		undo_docs << dhash
		ealias := jrn_entry_alias_s(j.tenant, stream, item.seq)
		prev_target := store_alias(msh, ealias)
		if e := jrn_store_set_alias(j.store_id, ealias, dhash) {
			refusal = jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: entry pointer write failed at seq ${item.seq}',
				e)
			break
		}
		undo_aliases << StoreAliasUndo{
			name: ealias
			prev: prev_target or { '' }
			had:  prev_target != none
		}
		cls[i].payload = addr
		cls[i].hash = hash
		cls[i].entry = entry
		cls[i].dhash = dhash
		prev = hash
	}
	last := items.last()
	lastc := cls.last()
	if refusal == none {
		// the head moves once, to the last entry (a pinned stream holds it already)
		mut durable_seq := 0
		if jrn_pinned(j, stream) {
			durable_seq, _ = jrn_durable_head(j, stream)
		}
		if durable_seq < last.seq {
			halias := jrn_head_alias_s(j.tenant, stream)
			hprev := store_alias(msh, halias)
			if e := jrn_store_set_alias(j.store_id, halias, lastc.dhash) {
				refusal = jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: head advance failed at seq ${last.seq}',
					e)
			} else {
				undo_aliases << StoreAliasUndo{
					name: halias
					prev: hprev or { '' }
					had:  hprev != none
				}
			}
		}
	}
	if refusal == none && rid_key != '' {
		// cx-platform-store#175: the served page's request id, in this commit
		undo_aliases << jrn_rid_record(mut msh, rid_key, rid_val, items[0].seq, items.len,
			stream)
	}
	if refusal == none && !is_def && cur_seq == 0 {
		// the stream's genesis: recorded in the persisted index, in this commit
		if e := jrn_index_stream(j.store_id, j.tenant, stream) {
			refusal = jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: stream index write failed at seq ${last.seq}',
				e)
		}
	}
	if r := refusal {
		// put back what the batch staged; an enclosing scope's records stay
		store_put_docs_undo(mut msh, undo_docs, undo_aliases)
		if msh.held_recs.len > held0 {
			msh.held_recs = msh.held_recs[..held0].clone()
		}
		if outermost && !dirty0 && msh.held_recs.len == 0 {
			msh.flush_dirty = false
		}
		store_flush_release(mut msh) or {}
		// the stream's in-process head is the durable one again
		jrn_refresh_head(mut j, stream)
		return r
	}
	if cl := commit_level {
		msh.next_level = cl
		msh.next_set = true
	}
	mut held_err := ?cx.Node(none)
	// the flushes that handed the store's staged state to the log, before this commit's
	handed0 := if msh.obj_pack != unsafe { nil } { msh.obj_pack.handed() } else { u64(0) }
	store_flush_release_gc(mut msh) or {
		jrn_take_back_seam_221()
		store_lock_enter(mut msh)
		// https://github.com/cx-home/cx-platform-store/issues/221 (journal.md 3.2): the op-lock was
		// let go for the commit; when another handle's entry already follows the batch in the
		// stream (chained on its last), or another commit already wrote the batch's records (a
		// flush handed the store's staged state to the log since this one's), the batch cannot
		// be taken out alone — it is held whole, as a held single append is, and nothing is undone
		follows := store_alias(msh, jrn_entry_alias_s(j.tenant, stream, last.seq + 1)) != none
			|| (msh.obj_pack != unsafe { nil } && msh.obj_pack.handed() != handed0)
		if !follows {
			store_put_docs_undo(mut msh, undo_docs, undo_aliases)
		}
		store_lock_exit(mut msh)
		if !follows {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: durable flush failed at seq ${items[0].seq}..${last.seq}: ${err.msg()}')
		}
		held_err = jrn_append_held_err(mut msh, items[0].seq, 'entries ${items[0].seq}..${last.seq}: ${err.msg()}')
	}
	// the in-process head, forward only (the jmu is held whole: no append of
	// this handle ran meanwhile; a sibling handle's may have, past it)
	if is_def {
		if last.seq > j.head_seq {
			j.head_seq = last.seq
			j.head_hash = lastc.hash
			jrn_seen_put(mut j, jrn_head_alias_s(j.tenant, stream), lastc.dhash + '|' + lastc.hash)
		}
	} else {
		mut st := jrn_named_state(mut j, stream)
		if last.seq > st.head_seq {
			st.head_seq = last.seq
			st.head_hash = lastc.hash
			jrn_seen_put(mut j, jrn_head_alias_s(j.tenant, stream), lastc.dhash + '|' + lastc.hash)
		}
	}
	if e := held_err {
		return e
	}
	// the answer: the entries as append answers each (its event attached)
	mut out := []cx.Node{cap: items.len}
	for i, item in cls {
		if item.entry.is_element() {
			mut ret := *item.entry.element()
			ret.items << cx.mk_element(cx.Element{
				name:  'event'
				items: [events[i]]
			})
			out << cx.mk_element(ret)
		} else {
			out << item.entry
		}
	}
	return jrn_seq(out)
}

// ── reads ───────────────────────────────────────────────────────────────

// jrn_opt_stream reads an optional trailing stream key off args[idx]; absent or
// non-string → '' (the default stream, §2.1.1).
fn jrn_opt_stream(args []cx.Node, idx int) string {
	if args.len > idx {
		if args[idx].is_scalar_node() && args[idx].scalar_kind() == .atom_type {
			// a stream KEY spelled as an atom — `:default`, `:all` — keeps its
			// colon: the atom is the key, never a stream named by its text.
			return ':' + args[idx].string_value()
		}
		if s := jrn_arg_str(args[idx]) {
			return s
		}
	}
	return ''
}

// jrn_map_stream reads an opts/attribution map's `stream` key the way
// jrn_opt_stream reads a positional one: an atom keeps its colon.
fn jrn_map_stream(m cx.Node) ?string {
	if m.is_map_node() {
		for e in m.map_entries() {
			if e.key_image_is('stream') && !e.is_decl() && e.value.is_scalar_node()
				&& e.value.scalar_kind() == .atom_type {
				return ':' + e.value.string_value()
			}
		}
	}
	return jrn_map_get(m, 'stream')
}

fn jrn_read(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: read expects (journal, seq)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	seq := jrn_arg_int(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: read expects an integer seq')
	}
	if seq < 1 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: seq < 1')
	}
	stream := jrn_opt_stream(args, 2)
	if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return jrn_read_unseen(args[0], stream) } // unknown stream → absence
		if n := jrn_state_entry_node_of(j, stream, st, seq) {
			return n
		}
		if st.head_seq == 0 || seq <= st.head_seq {
			return jrn_read_unseen(args[0], stream)
		}
		return jrn_empty()
	}
	if node := jrn_entry_node(j, seq) {
		return node
	}
	// out-of-range read → absence, not null/err (§2.5)
	if j.head_seq == 0 || seq <= j.head_seq {
		return jrn_read_unseen(args[0], stream)
	}
	return jrn_empty()
}

// jrn_read_unseen — a read that found no entry where the handle holds no head of the stream, or
// at a seq its head says the stream holds, answers absence; on a store mounted over a wire it
// first reads the stream's durable head, and a refused or failed head read is the answer, never
// absence (cx-platform-store#188: a daemon refuses a run-lane stream's aliases — also a stream
// that took the lane after this handle read its head — and the read answered () for an entry the
// stream holds; as jrn_since / jrn_slice answer jrn_refresh_head_err — cx-platform-connector#56).
// A read that finds its entry, or asks past the head, pays no round trip (DESIGN-188 rule 2); a
// local store's miss is absence as before, and a group handle keeps its own answer.
fn jrn_read_unseen(h cx.Node, stream string) cx.Node {
	if fr := jrn_wire_head_fault(h, stream) {
		return fr
	}
	return jrn_empty()
}

// jrn_wire_head_fault — on a journal whose store is mounted over a wire (not a group handle):
// the stream's durable head read, and its refusal or failure; none on a local store or when
// the read answered (cx-platform-store#188)
fn jrn_wire_head_fault(h cx.Node, stream string) ?cx.Node {
	mut j, _, ok := jrn_get_open(h)
	if !ok || j.group != '' {
		return none
	}
	msh := store_lookup(j.store_id) or { return none }
	if !store_remote_active(msh) {
		return none
	}
	return jrn_refresh_head_err(mut j, stream)
}

fn jrn_collect_range(j &Journal, from int, to int) []cx.Node {
	mut items := []cx.Node{}
	mut lo := from
	if lo < j.base_seq + 1 {
		lo = j.base_seq + 1
	}
	mut hi := to
	if hi > j.head_seq {
		hi = j.head_seq
	}
	for s in lo .. hi + 1 {
		if node := jrn_entry_node(j, s) {
			items << node
		}
	}
	return items
}

// jrn_collect_range_err — jrn_collect_range for the range reads (slice,
// since) that must not read a store fault as an absent entry
// (cx-platform-store#91, #1293): an entry whose read faults ends the read with
// that fault, never a short page. A seq the store does not hold is skipped, as
// in jrn_collect_range.
fn jrn_collect_range_err(j &Journal, from int, to int, verb string) ([]cx.Node, ?cx.Node) {
	mut items := []cx.Node{}
	mut lo := from
	if lo < j.base_seq + 1 {
		lo = j.base_seq + 1
	}
	mut hi := to
	if hi > j.head_seq {
		hi = j.head_seq
	}
	for s in lo .. hi + 1 {
		// cx-private#2106: an entry outside the bounded window is read as its node
		if !jrn_ecache_has(j.ecache, s) {
			if n := jrn_store_entry_node_local(j.store_id, j.tenant, '', s) {
				items << jrn_hydrate_entry(j.store_id, n)
				continue
			}
		}
		text, found, ef := jrn_entry_text_err(j, s)
		if f := ef {
			return []cx.Node{}, jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: journal:${verb} could not read the entry at seq ${s}',
				f)
		}
		if !found {
			continue
		}
		e := jrn_parse_entry(text) or { continue }
		items << jrn_hydrate_entry(j.store_id, cx.mk_element(e))
	}
	return items, none
}

fn jrn_slice(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: slice expects (journal, from, to)')
	}
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	from := jrn_arg_int(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: slice from')
	}
	to := jrn_arg_int(args[2]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: slice to')
	}
	if from > to {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: from > to')
	}
	stream := jrn_opt_stream(args, 3)
	// #628: reads see the live tail on a shared root — refresh the durable
	// head, and resolve cache-missed entries through the store.
	if fr := jrn_refresh_head_err(mut j, stream) {
		if j.group == '' {
			return fr
		}
	}
	// Stream 7 (L122 :gapless — journal.md §4.4): under a declared :gapless
	// floor an explicit-`from` read below the retained floor refuses loudly
	// instead of silently clamping to the seam.
	base := jrn_stream_base(j, stream)
	if jrn_floor_declared(j, 'gapless') && base > 0 && from <= base {
		return cst_pin_refusal('journal:slice', 'gapless', from, base,
			'read from above the retained floor, or fold-from over the covering snapshot')
	}
	items := if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return jrn_empty() }
		jrn_state_collect_range_of(j, stream, st, from, to)
	} else {
		got, fault := jrn_collect_range_err(j, from, to, 'slice')
		if f := fault {
			return f
		}
		got
	}
	projected, perr, pok := jrn_read_opts_project(args, 4, 'slice', items)
	if !pok {
		return perr
	}
	if projected.len == 0 {
		return jrn_empty() // empty window → absence (§2.5)
	}
	return jrn_seq(projected)
}

// jrn_read_opts_project applies the §3.8 valid-at projection to a range
// read's collected entries when a trailing opts map carries it. `at-seq`
// does NOT ride slice/since — their explicit range IS the TX axis — so its
// presence is a teaching refusal, never a silent ignore.
fn jrn_read_opts_project(args []cx.Node, idx int, verb string, items []cx.Node) ([]cx.Node, cx.Node, bool) {
	if args.len <= idx {
		return items, jrn_null(), true
	}
	opts := args[idx]
	if _ := jrn_map_get_int(opts, 'at-seq') {
		return []cx.Node{}, mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: at-seq does not ride ${verb} — the explicit range IS the TX axis; pin with fold/replay opts or cut with temporal-slice'), false
	}
	has_vt, vt_ns, verr, vok := jrn_opt_valid_at(opts)
	if !vok {
		return []cx.Node{}, verr, false
	}
	if !has_vt {
		return items, jrn_null(), true
	}
	out, errn, ok := jrn_temporal_project(items, false, 0, true, vt_ns)
	if !ok {
		return []cx.Node{}, errn, false
	}
	return out, jrn_null(), true
}

// jrn_since_wait_ms reads `since`'s `wait-ms` (its trailing opts, the
// fourth argument): 0 when absent, else 1 to 10,000 ms (journal.md §3.3).
fn jrn_since_wait_ms(name string, args []cx.Node) !i64 {
	if name != 'journal-since' || args.len < 4 || !args[3].is_map_node() {
		return 0
	}
	ws := jrn_map_get(args[3], 'wait-ms') or { return 0 }
	if ws == '' || !ws.bytes().all(it.is_digit()) || ws.i64() < 1 || ws.i64() > 10000 {
		return error('E_JOURNAL_ARG_INVALID: since wait-ms is a whole number of milliseconds, 1 to 10000 (got ${ws})')
	}
	return ws.i64()
}

// jrn_since_head — the stream's head seq as the handle holds it
fn jrn_since_head(j &Journal, stream string) i64 {
	if jrn_is_default(stream) {
		return j.head_seq
	}
	st := jrn_named_get(j, stream) or { return 0 }
	return st.head_seq
}

fn jrn_since(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: since expects (journal, from)')
	}
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	from := jrn_arg_int(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: since from')
	}
	stream := jrn_opt_stream(args, 2)
	wait_ms := jrn_since_wait_ms('journal-since', args) or { return mk_err(jrn_err_arg_invalid, err.msg()) }
	// #628: reads see the live tail on a shared root (see jrn_slice).
	if fr := jrn_refresh_head_err(mut j, stream) {
		if j.group == '' {
			return fr
		}
	}
	if wait_ms > 0 {
		// a waiting read: the head is read again every 10 ms until the
		// stream holds `from` or the wait ends (journal.md §3.3)
		deadline := time.now().add(wait_ms * time.millisecond)
		for jrn_since_head(j, stream) < from && time.now() < deadline {
			time.sleep(10 * time.millisecond)
			if fr := jrn_refresh_head_err(mut j, stream) {
				if j.group == '' {
					return fr
				}
			}
		}
	}
	// Stream 7 (L122 :gapless — see jrn_slice).
	base := jrn_stream_base(j, stream)
	if jrn_floor_declared(j, 'gapless') && base > 0 && from <= base {
		return cst_pin_refusal('journal:since', 'gapless', from, base,
			'read from above the retained floor, or fold-from over the covering snapshot')
	}
	items := if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return jrn_empty() }
		jrn_state_collect_range_of(j, stream, st, from, st.head_seq)
	} else {
		got, fault := jrn_collect_range_err(j, from, j.head_seq, 'since')
		if f := fault {
			return f
		}
		got
	}
	projected, perr, pok := jrn_read_opts_project(args, 3, 'since', items)
	if !pok {
		return perr
	}
	if projected.len == 0 {
		return jrn_empty()
	}
	return jrn_seq(projected)
}

// jrn_source implements [$journal:source]: the stream's retained committed
// [entry] sequence in seq order (`:default` when the stream key is omitted)
// — THE journal-stream source-reference form for planar comprehensions
// (code.md §7.8, ruling L97; journal.md §3.3). Equivalent to `since 1` over
// the stream, subject to the §2.8 retention floor; the reference's E3
// position is the stream's head-seq.
fn jrn_source(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: source expects (journal, stream?)')
	}
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	stream := jrn_opt_stream(args, 1)
	if stream == jrn_all_streams {
		// the stream SET: every stream's retained entries, stream by stream
		// in jrn_stream_names order, each in seq order (no cross-stream
		// total order exists — L131); a named stream's entry carries its
		// stream= so a fold can tell the streams apart.
		for name in jrn_stream_names(j) {
			if fr := jrn_refresh_head_err(mut j, name) {
				if j.group == '' {
					return fr
				}
			}
		}
		mut all := []cx.Node{}
		for name in jrn_stream_names(j) {
			if jrn_is_default(name) {
				all << jrn_collect_range(j, 1, j.head_seq)
			} else {
				st := jrn_named_get(j, name) or { continue }
				all << jrn_state_collect_range_of(j, name, st, 1, st.head_seq)
			}
		}
		if all.len == 0 {
			return jrn_empty()
		}
		return jrn_seq(all)
	}
	// #628: reads see the live tail on a shared root (see jrn_slice).
	if fr := jrn_refresh_head_err(mut j, stream) {
		if j.group == '' {
			return fr
		}
	}
	items := if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return jrn_empty() }
		jrn_state_collect_range_of(j, stream, st, 1, st.head_seq)
	} else {
		jrn_collect_range(j, 1, j.head_seq)
	}
	if items.len == 0 {
		return jrn_empty()
	}
	return jrn_seq(items)
}

// jrn_streams enumerates the journal's non-empty stream keys (§2.1.1) in the
// one order of the `:all` set (jrn_stream_names): the `:default` stream (if it
// has any entries), then the named streams by name — whatever was read before.
// The map's own order was by name up to a lazy handle's first walk
// (jrn_named_all) and insertion order after it, so one journal listed its
// streams two ways (https://github.com/cx-home/cx-platform-store/issues/147).
// Empty journal → absence ().
fn jrn_streams(args []cx.Node) ?cx.Node {
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	mut items := []cx.Node{}
	for name in jrn_stream_names(j) {
		items << jrn_str(name)
	}
	if items.len == 0 {
		return jrn_empty()
	}
	return jrn_seq(items)
}

fn jrn_head(args []cx.Node) ?cx.Node {
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	stream := jrn_opt_stream(args, 1)
	// #628: the head read sees the live tail on a shared root.
	if fr := jrn_refresh_head_err(mut j, stream) {
		if j.group == '' {
			return fr
		}
	}
	if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return jrn_empty() }
		if st.head_seq < 1 {
			return jrn_empty()
		}
		return jrn_state_entry_node_of(j, stream, st, st.head_seq) or { return jrn_empty() }
	}
	if j.head_seq < 1 {
		return jrn_empty() // empty journal → absence (§3.3)
	}
	node := jrn_entry_node(j, j.head_seq) or { return jrn_empty() }
	return node
}

// jrn_head_fresh implements [$journal:head-fresh] — the DECLARED-FRESH head
// verb (stream 7 F1, #714 item 1; journal.md §4.4): `head` answers the
// handle's cached view and makes NO freshness claim; this distinct, IMPURE
// verb re-resolves the durable head through the SUBSTRATE first.
//   - mem://: the live in-process instance IS the substrate — nothing to
//     re-take.
//   - remote-active backing: every alias read already asks the daemon's
//     table over the wire (#645) — the refresh below IS substrate-fresh.
//   - read-only LOCAL handle (file/cxobj/cxpack): the private-snapshot view
//     (exactly where the silent-stale class lives — the supported
//     cross-process shape is one writer + N read-only readers) is re-TAKEN
//     from disk through the normal capability-gated open path, then swapped
//     in place (store_swap_read_view). A capability denial or integrity
//     refusal propagates loudly — never a silently-unrefreshed answer.
// After the substrate step, the ordinary forward-only head refresh + the
// store read-through answer the fresh head [entry] (absence on an empty
// stream, like `head`).
fn jrn_head_fresh(args []cx.Node) ?cx.Node {
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	stream := jrn_opt_stream(args, 1)
	mut ms := store_lookup(j.store_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: backing store is gone')
	}
	if ms.read_only && ms.backend in ['file', 'cxobj', 'cxpack'] && !store_remote_active(ms) {
		mut ro_attrs := [cx.Attribute{
			name:  'read-only'
			value: cx.sv_of('true')
		}]
		if ms.enc_key_id != '' {
			ro_attrs << cx.Attribute{
				name:  'encrypt-key-id'
				value: cx.sv_of(ms.enc_key_id)
			}
		}
		if ms.encoding != '' {
			ro_attrs << cx.Attribute{
				name:  'encoding'
				value: cx.sv_of(ms.encoding)
			}
		}
		if ms.compression != '' {
			ro_attrs << cx.Attribute{
				name:  'compression'
				value: cx.sv_of(ms.compression)
			}
		}
		ro_opts := cx.mk_element(cx.Element{
			name:  'map'
			attrs: ro_attrs
		})
		res := store_stdlib_builtin('store-open-opts', [jrn_str(ms.url), ro_opts]) or {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: head-fresh substrate reopen failed for ${store_url_redact_userinfo(ms.url)}')
		}
		if is_err_value(res) {
			return res
		}
		scratch_id := store_handle_of(res) or {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: head-fresh scratch handle missing')
		}
		mut fresh := store_lookup(scratch_id) or {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: head-fresh scratch store lost')
		}
		store_lock_enter(mut ms)
		store_swap_read_view(mut ms, mut fresh)
		store_lock_exit(mut ms)
		// store#151 P10: the run directory is the laned streams' head and is kept
		// a store id; the view just swapped in carries its own log and catalog,
		// so the reader's directory is dropped and the next touch loads it from them
		jrn_run_dir_drop(j.store_id)
		store_stdlib_builtin('store-close', [res]) or { jrn_null() }
	}
	if fr := jrn_refresh_head_err(mut j, stream) {
		if j.group == '' {
			return fr
		}
	}
	if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return jrn_empty() }
		if st.head_seq < 1 {
			return jrn_empty()
		}
		return jrn_state_entry_node_of(j, stream, st, st.head_seq) or { return jrn_empty() }
	}
	if j.head_seq < 1 {
		return jrn_empty()
	}
	node := jrn_entry_node(j, j.head_seq) or { return jrn_empty() }
	return node
}

// jrn_query filters entries whose hydrated form matches a CXPath (§3.3;
// store.md §6 query semantics). Returns matching entries in seq order;
// empty when none match.
//
// The path is evaluated by the REAL engine against each hydrated entry
// bound as $doc — the same evaluator `cx select` and an inline `$doc/…`
// read use — so a predicate means what CXPath says it means. It used to
// be stripped: `index('[')` cut the trailing predicate off and the verb
// matched the last element-name step alone, so
// `/event/promo[@valid-from]` answered with EVERY entry carrying a
// promo, a silent SUPERSET of what was asked (#782). A deliberate subset
// would have been defensible; a silent one is not, and answering the
// real predicate is the direction the spec text already promises.
fn jrn_query(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: query expects (journal, cxpath)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	path_text := (jrn_arg_str(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: query expects a CXPath string')
	}).trim_space()
	if path_text.len == 0 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: query expects a non-empty CXPath')
	}
	// The query path is ENTRY-RELATIVE: §3.3's own example is
	// '/event/do[@*=…]', where the leading step addresses the entry's
	// [event] child, and "or envelope attrs" reaches the entry's own
	// attributes ('/@actor'). The engine's bare `/…` is root-NAMED
	// (`/entry/event/do` under `cx select`), so the surface path is
	// anchored to the entry with an explicit $doc — same evaluator,
	// the documented rooting.
	expr := if path_text.starts_with('$') {
		path_text
	} else if path_text.starts_with('/') {
		'\$doc' + path_text
	} else {
		'\$doc/' + path_text
	}
	mut items := []cx.Node{}
	for s in 1 .. j.head_seq + 1 {
		node := jrn_entry_node(j, s) or { continue }
		if !node.is_element() {
			continue
		}
		res := select_path_on_node(node, expr) or {
			// A path the engine refuses is the CALLER's error, reported
			// once for the query rather than silently narrowing it to the
			// entries that happened to parse.
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: query path ${path_text}: ${err.msg()}')
		}
		if res.count > 0 {
			items << node
		}
	}
	if items.len == 0 {
		return jrn_empty()
	}
	return jrn_seq(items)
}

// ── verify (a finding, not a fault — §3.6) ─────────────────────────────────

fn jrn_verification(valid bool, checked_from int, checked_to int, head_hash string, first_bad int, reason string) cx.Node {
	mut attrs := [
		cx.Attribute{
			name:  'valid'
			value: cx.sv_of(valid)
		},
		cx.Attribute{
			name:  'checked-from'
			value: cx.sv_of(i64(checked_from))
		},
		cx.Attribute{
			name:  'checked-to'
			value: cx.sv_of(i64(checked_to))
		},
	]
	if valid {
		attrs << cx.Attribute{
			name:  'head-hash'
			value: cx.sv_of(head_hash)
		}
	} else {
		attrs << cx.Attribute{
			name:  'first-bad-seq'
			value: cx.sv_of(i64(first_bad))
		}
		attrs << cx.Attribute{
			name:  'reason'
			value: cx.sv_of(':' + reason)
		}
	}
	return cx.mk_element(cx.Element{
		name:  'verification'
		attrs: attrs
	})
}

// jrn_verify_step applies the per-entry chain checks to ONE entry text against
// the running walk state: dense seq, prev-hash link, genesis anchor, and the
// hash recompute over the canonical bytes (which include the `stream` attr for
// a named stream). Returns (ok, reason, stored-hash) — the shared body of
// every chain walk, whether the texts come from the store by seq
// (jrn_walk_verify / jrn_walk_verify_state) or from a materialized run
// (jrn_walk_verify_texts, the ingest feed's pre-landing check).
fn jrn_verify_step(text string, s int, base_seq int, hash_algo string, expected_prev string, prev_seq int) (bool, string, string) {
	e := jrn_parse_entry(text) or { return false, 'seq-gap', '' }
	got_seq := jrn_entry_attr(e, 'seq').int()
	if got_seq != prev_seq + 1 {
		return false, 'seq-gap', ''
	}
	got_prev := jrn_entry_attr(e, 'prev-hash')
	// Genesis check only when the walk begins at seq=1 of a non-compacted
	// chain (base_seq=0); a compaction seam anchors against the snapshot
	// anchor-hash instead of the genesis sentinel (§4.10).
	if s == 1 && base_seq == 0 && got_prev != jrn_genesis_prev {
		return false, 'genesis-invalid', ''
	}
	if got_prev != expected_prev {
		return false, 'link-broken', ''
	}
	// re-hash the canonical bytes and compare. I1 row 11: verify covers the
	// payload ADDRESS — no payload fetch, so all three checks pass with
	// payloads lawfully destroyed.
	stored_hash := jrn_entry_attr(e, 'hash')
	canonical := jrn_canonical_bytes(got_seq, jrn_entry_attr(e, 'tenant'), jrn_entry_attr(e,
		'stream'), jrn_entry_attr(e, 'actor'), jrn_entry_attr(e, 'authority'), jrn_entry_attr(e,
		'ts'), got_prev, jrn_entry_attr(e, 'payload'))
	recomputed := jrn_compute_hash(hash_algo, canonical) or { return false, 'hash-mismatch', '' }
	if recomputed != stored_hash {
		return false, 'hash-mismatch', ''
	}
	return true, '', stored_hash
}

// jrn_verify_alias_docs — cx-platform-store#176 S2 (RULING DECIDE-1 01:47 ET 12-10 (1)): the
// entry documents found at a laned stream's entry aliases, by seq. A laned entry is a frame of
// its run and has no entry alias, so a document there is evidence, not noise: verify checks it
// too, in the chain's context, and reports its first failure as the chain's at that seq. One
// prefix probe a verify, and only for a stream the run directory holds; a classic stream (no
// runs) answers none and verify reads as before.
fn jrn_verify_alias_docs(store_id int, tenant string, stream string, from int, to int) map[int]string {
	mut out := map[int]string{}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return out
	}
	st := if jrn_is_default(stream) { '' } else { stream }
	dir.mu.rlock()
	mut laned := false
	if rs := dir.streams[jrn_run_key(tenant, st)] {
		laned = rs.runs.len > 0
	}
	dir.mu.runlock()
	if !laned {
		return out
	}
	mut ms := store_lookup(store_id) or { return out }
	if store_remote_active(ms) {
		return out
	}
	pre := if st == '' {
		'cx-journal/entry/${tenant}/'
	} else {
		'cx-journal/entry/${tenant}/s/${st}/'
	}
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	// a window of a few seqs asks its own seqs' aliases (one map lookup each); a long walk
	// passes over the hot aliases once with no allocation but a hit's (a store's other
	// streams' entry aliases share the prefix: 12,000 of them cost a windowed verify
	// 3.56 MB and 3.3 ms when each was copied out, VWIN-176)
	if to - from < 64 {
		for s in from .. to + 1 {
			if h := store_alias(ms, '${pre}${s}') {
				out[s] = h
			}
		}
		return out
	}
	store_names_settle(ms)
	for k, v in ms.aliases {
		if k.len > pre.len && k.starts_with(pre) && jrn_all_digits(k, pre.len) {
			out[k[pre.len..].int()] = v
		}
	}
	if ms.cold != unsafe { nil } {
		for p in ms.cold.alias_prefixed(pre) {
			if p[0] !in ms.aliases && p[0] !in ms.cold_alias_dead
				&& jrn_all_digits(p[0], pre.len) {
				out[p[0][pre.len..].int()] = p[1]
			}
		}
	}
	return out
}

// jrn_all_digits — s[from..] is one or more ASCII digits
fn jrn_all_digits(s string, from int) bool {
	if from >= s.len {
		return false
	}
	for i in from .. s.len {
		if s[i] < `0` || s[i] > `9` {
			return false
		}
	}
	return true
}

// jrn_verify_alias_doc_step — the entry document at seq `s`'s alias (when `docs` holds one and
// the lane holds that seq), checked as jrn_verify_step checks the entry it walked: (ok, reason)
fn jrn_verify_alias_doc_step(docs map[int]string, store_id int, tenant string, stream string, text string, walked_hash string, s int, base_seq int, hash_algo string, expected_prev string, prev_seq int) (bool, string) {
	dh := docs[s] or { return true, '' }
	st := if jrn_is_default(stream) { '' } else { stream }
	_, _ := jrn_run_find(store_id, tenant, st, s) or { return true, '' }
	// a laned append writes no entry alias: an alias here whose document cannot be read is
	// never lawful, and fails as a missing entry does
	dtext := jrn_store_get_doc_text(store_id, dh) or { return false, 'seq-gap' }
	if dtext == text {
		return true, ''
	}
	ok, reason, dhash := jrn_verify_step(dtext, s, base_seq, hash_algo, expected_prev, prev_seq)
	if !ok {
		return ok, reason
	}
	// a document consistent with itself is still another entry unless its hash is the
	// walked entry's: on the classic path it breaks the next link (or the head)
	if dhash != walked_hash {
		return false, 'link-broken'
	}
	return true, ''
}

// jrn_erase_checked — cx-platform-store#176: an opened journal whose store's erased list
// cannot be read is refused (its run directory load failed), never opened with the erased
// payloads back
fn jrn_erase_checked(r ?cx.Node) ?cx.Node {
	n := r or { return none }
	if g_jrun_erased_n == 0 || is_err_value(n) {
		return n
	}
	id := jrn_handle_of(n) or { return n }
	j := journal_lookup(id) or { return n }
	e := jrun_erase_err(j.store_id)
	if e == '' {
		return n
	}
	jrn_close([n]) or {}
	return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: ${e}')
}

// jrn_walk_verify re-hashes every entry in [from..to], checking content hash,
// prev-hash links, and seq density. `prev_anchor` is the hash the first entry's
// prev-hash must equal (the genesis sentinel, or a predecessor / snapshot
// anchor at a seam). Returns the verification finding VALUE. #1246: each entry
// text is read from the store by seq and dropped — verify walks a chain of any
// length in constant resident bytes.
fn jrn_walk_verify(j &Journal, from int, to int, prev_anchor string) cx.Node {
	mut expected_prev := prev_anchor
	mut prev_seq := from - 1
	mut head_h := j.head_hash
	adocs := jrn_verify_alias_docs(j.store_id, j.tenant, '', from, to)
	for s in from .. to + 1 {
		text, found, ef := jrn_entry_text_err(j, s)
		if f := ef {
			// A store fault is not a seq-gap (#1293) — it is not a finding
			// about this chain at all, so verify raises it rather than
			// reporting an integrity failure it did not observe.
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not read entry at seq ${s} to verify it',
				f)
		}
		if !found {
			return jrn_verification(false, from, to, '', s, 'seq-gap')
		}
		ok, reason, stored_hash := jrn_verify_step(text, s, j.base_seq, j.hash_algo,
			expected_prev, prev_seq)
		if !ok {
			return jrn_verification(false, from, to, '', s, reason)
		}
		if adocs.len > 0 {
			aok, areason := jrn_verify_alias_doc_step(adocs, j.store_id, j.tenant, '', text,
				stored_hash, s, j.base_seq, j.hash_algo, expected_prev, prev_seq)
			if !aok {
				return jrn_verification(false, from, to, '', s, areason)
			}
		}
		prev_seq = s
		expected_prev = stored_hash
		head_h = stored_hash
	}
	return jrn_verification(true, from, to, head_h, 0, '')
}

// jrn_walk_verify_texts walks a MATERIALIZED run of entry texts — the ingest
// feed verifies a source chain it holds in hand, before any of it lands
// (journal_ingest.v). texts[i] is the entry at seq = base_seq + 1 + i.
fn jrn_walk_verify_texts(texts []string, base_seq int, head_hash string, hash_algo string, from int, to int, prev_anchor string) cx.Node {
	mut expected_prev := prev_anchor
	mut prev_seq := from - 1
	mut head_h := head_hash
	for s in from .. to + 1 {
		idx := s - base_seq - 1
		if idx < 0 || idx >= texts.len {
			return jrn_verification(false, from, to, '', s, 'seq-gap')
		}
		ok, reason, stored_hash := jrn_verify_step(texts[idx], s, base_seq, hash_algo,
			expected_prev, prev_seq)
		if !ok {
			return jrn_verification(false, from, to, '', s, reason)
		}
		prev_seq = s
		expected_prev = stored_hash
		head_h = stored_hash
	}
	return jrn_verification(true, from, to, head_h, 0, '')
}

// jrn_state_live_hash returns the stored hash of a named stream's entry at seq.
fn jrn_state_live_hash(j &Journal, stream string, st &StreamState, seq int) string {
	text := jrn_state_entry_text(j, stream, st, seq) or { return '' }
	e := jrn_parse_entry(text) or { return '' }
	return jrn_entry_attr(e, 'hash')
}

// jrn_walk_verify_state mirrors jrn_walk_verify for a NAMED stream's chain
// (§2.1.1) — same per-entry checks (dense seq, link, genesis, hash recompute
// over the canonical bytes incl. the stream attr), reading each entry from the
// store by seq.
fn jrn_walk_verify_state(j &Journal, stream string, st &StreamState, hash_algo string, from int, to int, prev_anchor string) cx.Node {
	mut expected_prev := prev_anchor
	mut prev_seq := from - 1
	mut head_h := st.head_hash
	adocs := jrn_verify_alias_docs(j.store_id, j.tenant, stream, from, to)
	for s in from .. to + 1 {
		text, found, ef := jrn_state_entry_text_err(j, stream, st, s)
		if f := ef {
			// A store fault is not a seq-gap (#1293), on a named stream either.
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: could not read entry at seq ${s} of stream "${stream}" to verify it',
				f)
		}
		if !found {
			return jrn_verification(false, from, to, '', s, 'seq-gap')
		}
		ok, reason, stored_hash := jrn_verify_step(text, s, st.base_seq, hash_algo,
			expected_prev, prev_seq)
		if !ok {
			return jrn_verification(false, from, to, '', s, reason)
		}
		if adocs.len > 0 {
			aok, areason := jrn_verify_alias_doc_step(adocs, j.store_id, j.tenant, stream, text,
				stored_hash, s, st.base_seq, hash_algo, expected_prev, prev_seq)
			if !aok {
				return jrn_verification(false, from, to, '', s, areason)
			}
		}
		prev_seq = s
		expected_prev = stored_hash
		head_h = stored_hash
	}
	return jrn_verification(true, from, to, head_h, 0, '')
}

// ── §3.6 verify reconciliation (erasure_compliance §6, audit M29) ──────────
//
// The chain verdict stays SYNTACTIC (hashes cover the payload ADDRESS —
// valid=true with payloads lawfully gone, :payload-missing is never a
// chain-break reason). Payload integrity is the ADDITIVE report axis: every
// detached payload in the walked range is fetched and re-hashed
// (payloads-verified=M), and every payload-missing entry MUST reconcile
// against an ATTRIBUTED erasure record — the journaled shred-request whose
// [docs] scope covers the address, or the address's own [erased …] tombstone
// (redacted=N). A payload gone with NEITHER is evidence of tampering or key
// loss, never silently counted among the redactions: unattributed-missing=K,
// and any K>0 is a LOUD finding. The axis attrs appear only when the
// accounting engaged (N+K>0 — the L119 present-when-non-zero posture), all
// three together (the §9.1 balanced-account shape).

// jrn_erasure_covered collects every doc address named in the tenant's
// journaled erase-subject records ([docs [d <hash>]…] on the reserved
// cx:erasure stream) — THE evidence basis for an attributed redaction
// (audit M33: never key/payload absence alone).
fn jrn_erasure_covered(j &Journal) map[string]bool {
	mut covered := map[string]bool{}
	st := jrn_named_get(j, jrn_erase_stream) or { return covered }
	for s in st.base_seq + 1 .. st.head_seq + 1 {
		text := jrn_state_entry_text(j, jrn_erase_stream, st, s) or { continue }
		e := jrn_parse_entry(text) or { continue }
		addr := jrn_entry_attr(e, 'payload')
		if addr == '' {
			continue
		}
		rtxt := jrn_store_get_doc_text(j.store_id, addr) or { continue }
		rdoc := cx.parse(rtxt) or { continue }
		if rdoc.elements.len == 0 {
			continue
		}
		r0 := rdoc.elements[0]
		if !r0.is_element() {
			continue
		}
		re := r0.element()
		if re.name != 'erase-subject' {
			continue
		}
		for it in re.items {
			if it.is_element() && it.element().name == 'docs' {
				for d in it.element().items {
					if d.is_element() && d.element().name == 'd' && d.element().items.len > 0 {
						v := d.element().items[0]
						if v.is_scalar_node() {
							covered[cx.scalar_value_str_public(v.scalar_value())] = true
						} else if v.is_text_node() {
							covered[v.text_node().value] = true
						}
					}
				}
			}
		}
	}
	return covered
}

// jrn_payload_axis runs the payload accounting over one chain's [from..to]
// (stream '' = the default chain). Returns (payloads-verified, redacted,
// unattributed-missing).
fn jrn_payload_axis(j &Journal, stream string, from int, to int) (int, int, int) {
	mut verified := 0
	mut redacted := 0
	mut unattributed := 0
	mut covered := map[string]bool{}
	mut covered_built := false
	for s in from .. to + 1 {
		text := if jrn_is_default(stream) {
			jrn_entry_text(j, s) or { continue }
		} else {
			st := jrn_named_get(j, stream) or { continue }
			jrn_state_entry_text(j, stream, st, s) or { continue }
		}
		e := jrn_parse_entry(text) or { continue }
		addr := jrn_entry_attr(e, 'payload')
		if addr == '' {
			continue
		}
		mut missing := true
		if ptxt := jrun_payload_text_of(j.store_id, &e, addr) {
			if rehash := cx.cx_text_hash(ptxt) {
				if rehash == addr {
					verified++
					continue
				}
			}
			if _ := jrn_tombstone_of(ptxt, addr) {
				// The tombstone IS the attribution (it carries shred-request=).
				redacted++
				continue
			}
			// Present but re-hashes wrong and is no tombstone: corrupt —
			// reconciled like a missing payload (fail-closed, never silently
			// counted verified).
			missing = true
		}
		if missing {
			if !covered_built {
				covered = jrn_erasure_covered(j)
				covered_built = true
			}
			if addr in covered {
				redacted++
			} else {
				unattributed++
			}
		}
	}
	return verified, redacted, unattributed
}

// jrn_axis_attach appends the engaged reconciliation axis to a valid
// [verification …] value.
fn jrn_axis_attach(v cx.Node, verified int, redacted int, unattributed int) cx.Node {
	if redacted + unattributed == 0 {
		return v
	}
	if v.is_element() {
		mut e := *v.element()
		e.attrs << cx.Attribute{
			name:  'redacted'
			value: cx.sv_of(i64(redacted))
		}
		e.attrs << cx.Attribute{
			name:  'payloads-verified'
			value: cx.sv_of(i64(verified))
		}
		e.attrs << cx.Attribute{
			name:  'unattributed-missing'
			value: cx.sv_of(i64(unattributed))
		}
		return cx.mk_element(e)
	}
	return v
}

// jrn_verify_with_axis wraps a syntactic walk verdict with the payload
// accounting (valid verdicts only — a broken chain reports its first fault).
fn jrn_verify_with_axis(j &Journal, stream string, from int, to int, v cx.Node) cx.Node {
	if v.is_element() {
		if jrn_entry_attr(v.element(), 'valid') != 'true' {
			return v
		}
	}
	verified, redacted, unattributed := jrn_payload_axis(j, stream, from, to)
	return jrn_axis_attach(v, verified, redacted, unattributed)
}

fn jrn_verify(args []cx.Node) ?cx.Node {
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	// Stream-scoped verify (§2.1.1): opts.stream selects a named stream's chain.
	stream := jrn_map_get(opts, 'stream') or { '' }
	if !jrn_is_default(stream) {
		// journal.md §3.2: a stream that keeps only its newest entry is read at
		// its live head — a sibling handle's append dropped the entry this
		// handle's cached head names
		mut jk, _, _ := jrn_get_open(args[0])
		if jrn_keeps_newest(mut jk, stream) {
			jrn_refresh_head(mut jk, stream)
		}
		st := jrn_named_get(j, stream) or {
			// cx-platform-store#188 row 5: over a wire, a head read the daemon refused (a run-lane
			// stream) is the answer — never valid over a range this handle could not read
			if fr := jrn_wire_head_fault(args[0], stream) {
				return fr
			}
			return jrn_verification(true, 0, 0, jrn_genesis_prev, 0, '') // unknown → vacuously valid
		}
		sfrom := jrn_map_get_int(opts, 'from') or { st.base_seq + 1 }
		sto := jrn_map_get_int(opts, 'to') or { st.head_seq }
		if sto > st.head_seq || sfrom < st.base_seq + 1 {
			return mk_err(jrn_err_seq_out_range, 'E_JOURNAL_SEQ_OUT_OF_RANGE: verify [${sfrom}..${sto}] beyond stream head ${st.head_seq}')
		}
		if st.head_seq == st.base_seq {
			if fr := jrn_wire_head_fault(args[0], stream) {
				return fr // cx-platform-store#188 row 5
			}
			return jrn_verification(true, 0, 0, jrn_genesis_prev, 0, '')
		}
		sanchor := if sfrom == st.base_seq + 1 && st.base_seq > 0 {
			st.seam_anchor
		} else if sfrom > 1 {
			jrn_entry_attr(jrn_parse_entry(jrn_state_entry_text(j, stream, st, sfrom - 1) or { '' }) or {
				cx.Element{}
			}, 'hash')
		} else {
			jrn_genesis_prev
		}
		return jrn_verify_with_axis(j, stream, sfrom, sto, jrn_walk_verify_state(j, stream, st, j.hash_algo, sfrom, sto, sanchor))
	}
	from := jrn_map_get_int(opts, 'from') or { j.base_seq + 1 }
	to := jrn_map_get_int(opts, 'to') or { j.head_seq }
	if to > j.head_seq || from < j.base_seq + 1 {
		return mk_err(jrn_err_seq_out_range, 'E_JOURNAL_SEQ_OUT_OF_RANGE: verify [${from}..${to}] beyond head ${j.head_seq}')
	}
	if j.head_seq == j.base_seq {
		if fr := jrn_wire_head_fault(args[0], stream) {
			return fr // cx-platform-store#188 row 5
		}
		return jrn_verification(true, 0, 0, jrn_genesis_prev, 0, '')
	}
	// The anchor for the first verified entry: the genesis sentinel for a fresh
	// chain, or the compaction-seam anchor (§4.10) for a compacted segment.
	anchor := if from == j.base_seq + 1 && j.base_seq > 0 {
		j.seam_anchor
	} else if from > 1 {
		jrn_entry_attr(jrn_parse_entry(jrn_entry_text(j, from - 1) or { '' }) or { cx.Element{} },
			'hash')
	} else {
		jrn_genesis_prev
	}
	return jrn_verify_with_axis(j, '', from, to, jrn_walk_verify(j, from, to, anchor))
}

fn jrn_verify_slice(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: verify-slice expects (journal, from, to)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	from := jrn_arg_int(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: verify-slice from')
	}
	to := jrn_arg_int(args[2]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: verify-slice to')
	}
	if from > to || from < 1 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: verify-slice from > to or from < 1')
	}
	if to > j.head_seq {
		return mk_err(jrn_err_seq_out_range, 'E_JOURNAL_SEQ_OUT_OF_RANGE: verify-slice to ${to} beyond head ${j.head_seq}')
	}
	// Anchor prev-hash of `from` against from-1's stored hash (or genesis).
	mut anchor := jrn_genesis_prev
	if from == j.base_seq + 1 && j.base_seq > 0 {
		anchor = j.seam_anchor
	} else if from > 1 {
		ptext := jrn_entry_text(j, from - 1) or {
			return mk_err(jrn_err_chain_broken, 'E_JOURNAL_CHAIN_BROKEN: predecessor of ${from} unreadable')
		}
		pe := jrn_parse_entry(ptext) or {
			return mk_err(jrn_err_chain_broken, 'E_JOURNAL_CHAIN_BROKEN: predecessor of ${from} unreadable')
		}
		anchor = jrn_entry_attr(pe, 'hash')
	}
	return jrn_verify_with_axis(j, '', from, to, jrn_walk_verify(j, from, to, anchor))
}

// ── §2.9 valid time & corrections — the reserved payload vocabulary +
//    the coherence verb (stream 8, bitemporal.md L115/L117) ─────────────────
//
// verify stays SYNTACTIC (hashes, links, density — §3.6). `coherence` is the
// semantic linter over the stream-8 reserved payload vocabulary: it walks the
// retained entries, checks the valid-from/valid-to carriers (half-open
// [from, to) — from strictly before to; an open end is the ABSENT attribute,
// never null) and the [supersedes hash= relation=] linkage (relation is
// TYPE-STRICT: the atom :correction or :amendment — :assertion is the
// no-supersedes classification, never a spelling on a linkage), then resolves
// each well-formed supersedes target against the tenant's retained entry
// hashes. Everything it reports is a FINDING value — never an [err], never a
// chain break. A target missing from a journal with a pruned floor is
// honestly :supersedes-unverifiable (it may live in pruned history), never a
// false :dangling-supersedes claim. Shredded payloads cannot be checked and
// are counted visibly (erased=N — the L119 honest-reporting posture).

// jrn_attr_lookup returns (value-as-string, data_type-or-''/'null', present)
// for one attribute of an element-shaped payload.
pub fn jrn_attr_lookup(e cx.Element, name string) (string, string, bool) {
	for a in e.attrs {
		if a.name == name {
			if a.value.is_null() {
				return '', 'null', true
			}
			dt := a.data_type() or { '' }
			return cx.scalar_value_str_public(a.value), dt, true
		}
	}
	return '', '', false
}

// jrn_vt_instant decodes a valid-from/valid-to carrier (ISO date or
// datetime/instant text) to comparable nanoseconds, or none when the value
// is not a temporal scalar. Lexicographic comparison is NOT sound here
// (mixed date/datetime grains and fractional seconds), so the carriers
// decode through the one datetime core.
pub fn jrn_vt_instant(v string) ?i64 {
	if v == '' {
		return none
	}
	dt := decode_datetime(time_datetime_node(v)) or { return none }
	return dt.instant_ns()
}

// jrn_coh_finding builds one [finding …] child for the [coherence] value.
fn jrn_coh_finding(kind string, stream string, seq int, hash string, reason string) cx.Node {
	mut attrs := [
		cx.Attribute{
			name:  'kind'
			value: cx.sv_of(':${kind}')
		},
	]
	if !jrn_is_default(stream) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'seq'
		value: cx.sv_of(i64(seq))
	}
	if hash != '' {
		attrs << cx.Attribute{
			name:  'hash'
			value: cx.sv_of(hash)
		}
	}
	if reason != '' {
		attrs << cx.Attribute{
			name:  'reason'
			value: cx.sv_of(reason)
		}
	}
	return cx.mk_element(cx.Element{
		name:  'finding'
		attrs: attrs
	})
}

// jrn_coh_check_payload runs the vocabulary + linkage checks over one
// element-shaped event payload. `hashes` is the tenant-wide retained entry
// hash set; `pruned` reports whether any of the tenant's chains has a
// pruned floor (compacted segment / retention boundary).
fn jrn_coh_check_payload(p cx.Element, stream string, seq int, hashes map[string]bool, pruned bool) []cx.Node {
	mut out := []cx.Node{}
	vf, vfdt, vfp := jrn_attr_lookup(p, 'valid-from')
	vt, vtdt, vtp := jrn_attr_lookup(p, 'valid-to')
	mut vf_ns := i64(0)
	mut vt_ns := i64(0)
	mut vf_ok := false
	mut vt_ok := false
	if vfp {
		if vfdt != 'null' {
			if ns := jrn_vt_instant(vf) {
				vf_ns = ns
				vf_ok = true
			}
		}
		if !vf_ok {
			out << jrn_coh_finding('temporal-vocab-invalid', stream, seq, '', 'valid-from is not a date/datetime')
		}
	}
	if vtp {
		if vtdt != 'null' {
			if ns := jrn_vt_instant(vt) {
				vt_ns = ns
				vt_ok = true
			}
		}
		if !vt_ok {
			out << jrn_coh_finding('temporal-vocab-invalid', stream, seq, '', 'valid-to is not a date/datetime')
		}
	}
	if vf_ok && vt_ok && vf_ns >= vt_ns {
		out << jrn_coh_finding('temporal-vocab-invalid', stream, seq, '', 'valid-from must be before valid-to (half-open [from, to))')
	}
	for it in p.items {
		if it.is_element() {
			if it.element().name != 'supersedes' {
				continue
			}
			h, _, hp := jrn_attr_lookup(it.element(), 'hash')
			r, rdt, rp := jrn_attr_lookup(it.element(), 'relation')
			if !hp || h == '' {
				out << jrn_coh_finding('temporal-vocab-invalid', stream, seq, '', 'supersedes missing hash=')
				continue
			}
			if !h.contains(':') {
				out << jrn_coh_finding('temporal-vocab-invalid', stream, seq, '', 'supersedes hash= is not a content address')
				continue
			}
			if !rp || rdt != 'atom' || r !in ['correction', 'amendment'] {
				out << jrn_coh_finding('temporal-vocab-invalid', stream, seq, '', 'relation must be the atom :correction or :amendment')
				continue
			}
			// Well-formed linkage — resolve the target. A malformed
			// [supersedes] above is never also resolved (one finding per
			// defect).
			if h in hashes {
				continue
			}
			if pruned {
				out << jrn_coh_finding('supersedes-unverifiable', stream, seq, h, '')
			} else {
				out << jrn_coh_finding('dangling-supersedes', stream, seq, h, '')
			}
		}
	}
	return out
}

// jrn_coh_scan walks one stream's retained entries, appending findings and
// bumping checked/erased counts. Returns (checked, erased).
fn jrn_coh_scan(j &Journal, stream string, hashes map[string]bool, pruned bool, mut findings []cx.Node) (int, int) {
	mut checked := 0
	mut erased := 0
	if jrn_is_default(stream) {
		for s in j.base_seq + 1 .. j.head_seq + 1 {
			node := jrn_entry_node(j, s) or { continue }
			if node.is_element() {
				if !jrn_entry_has_event(node.element()) {
					erased++
					continue
				}
				checked++
				ev := jrn_entry_event(node.element())
				if ev.is_element() {
					findings << jrn_coh_check_payload(ev.element(), stream, s, hashes, pruned)
				}
			}
		}
		return checked, erased
	}
	st := jrn_named_get(j, stream) or { return 0, 0 }
	for s in st.base_seq + 1 .. st.head_seq + 1 {
		node := jrn_state_entry_node_of(j, stream, st, s) or { continue }
		if node.is_element() {
			if !jrn_entry_has_event(node.element()) {
				erased++
				continue
			}
			checked++
			ev := jrn_entry_event(node.element())
			if ev.is_element() {
				findings << jrn_coh_check_payload(ev.element(), stream, s, hashes, pruned)
			}
		}
	}
	return checked, erased
}

// jrn_entry_has_event reports whether a hydrated entry carries its [event]
// child — absent means the payload doc was lawfully shredded (I1 row 11).
fn jrn_entry_has_event(e cx.Element) bool {
	for it in e.items {
		if it.is_element() {
			if it.element().name == 'event' {
				return true
			}
		}
	}
	return false
}

fn jrn_coherence(args []cx.Node, mut env MatchEnv) ?cx.Node {
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	scope := jrn_map_get(opts, 'stream') or { '' }
	// §3.9 (stream 21, L151): a given upcast chain engages the coverage
	// pre-flight — "would this fold cover all N entries?" — findings, never
	// aborts (verify stays syntactic; coherence owns coverage).
	mut has_up := false
	mut chain := jrn_null()
	if c := jrn_map_get_node(opts, 'upcast') {
		if e := jrn_chain_check(c, mut env) {
			return e
		}
		has_up = true
		chain = c
	}
	// Tenant-wide retained hash set + pruned-floor flag: linkage may cross
	// streams, so targets resolve against every retained chain regardless of
	// the walk's scope.
	mut hashes := map[string]bool{}
	mut pruned := j.base_seq > 0
	for s in j.base_seq + 1 .. j.head_seq + 1 {
		text := jrn_entry_text(j, s) or { continue }
		e := jrn_parse_entry(text) or { continue }
		hashes[jrn_entry_attr(e, 'hash')] = true
	}
	jrn_named_all(j)
	for sname, st in j.named {
		if st.base_seq > 0 {
			pruned = true
		}
		for s in st.base_seq + 1 .. st.head_seq + 1 {
			text := jrn_state_entry_text(j, sname, st, s) or { continue }
			e := jrn_parse_entry(text) or { continue }
			hashes[jrn_entry_attr(e, 'hash')] = true
		}
	}
	// Walk order is deterministic: the default stream first, named streams
	// sorted (the W6 set-snapshot convention). A scoped walk covers exactly
	// the named stream; an unknown stream is vacuously coherent (mirrors
	// verify's posture on unknown streams).
	mut findings := []cx.Node{}
	mut checked := 0
	mut erased := 0
	mut scoped := false
	if _ := jrn_map_get(opts, 'stream') {
		scoped = true
	}
	if scoped {
		c, er := jrn_coh_scan(j, scope, hashes, pruned, mut findings)
		checked += c
		erased += er
		if has_up {
			jrn_cov_scan(j, scope, chain, mut findings, mut env)
		}
	} else {
		c0, er0 := jrn_coh_scan(j, '', hashes, pruned, mut findings)
		checked += c0
		erased += er0
		mut names := j.named.keys()
		names.sort()
		for name in names {
			c, er := jrn_coh_scan(j, name, hashes, pruned, mut findings)
			checked += c
			erased += er
		}
		if has_up {
			jrn_cov_scan(j, '', chain, mut findings, mut env)
			for name in names {
				jrn_cov_scan(j, name, chain, mut findings, mut env)
			}
		}
	}
	mut attrs := [
		cx.Attribute{
			name:  'tenant'
			value: cx.sv_of(j.tenant)
		},
	]
	if scoped && !jrn_is_default(scope) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(scope)
		}
	}
	attrs << cx.Attribute{
		name:  'checked'
		value: cx.sv_of(i64(checked))
	}
	attrs << cx.Attribute{
		name:  'findings'
		value: cx.sv_of(i64(findings.len))
	}
	if erased > 0 {
		attrs << cx.Attribute{
			name:  'erased'
			value: cx.sv_of(i64(erased))
		}
	}
	return cx.mk_element(cx.Element{
		name:  'coherence'
		attrs: attrs
		items: findings
	})
}

// ── §3.8 the bitemporal read — {at-seq, valid-at} (stream 8, L118) ──────────
//
// A substrate-provided PURE projection [sequence entry] → [sequence entry],
// parameterized (tx-position, valid-instant), composed BEFORE the fold — the
// fold contract is untouched, and stream 21's upcasters take the SAME seam
// (a pure entry-sequence → entry-sequence stage ahead of the reducer).
// `at-seq` is the TX cut (quadrants 1–2 are the raw shipped reads); a given
// `valid-at` ENGAGES the projection (quadrants 3–4): the §2.9 as-of collapse
// — every in-cut :correction target is excluded across its whole extent
// (restoring a corrected fact is a NEW assertion, never un-dropping);
// every :amendment clamps its target's valid-to to the amender's own
// valid-from (the earliest clamp wins) — then the valid-at filter keeps the
// entries whose effective half-open [from, to) contains the instant.
// Entries without valid-time vocabulary are valid always. An event-less
// (shredded) entry cannot be judged and PASSES THROUGH VISIBLY — filtering
// it out would silently under-report a redaction (L119). Malformed reserved
// vocabulary under an ENGAGED projection refuses CXER4618 loudly — the
// chain's vocabulary, distinct from CXER4610 (the caller's own args).

pub const jrn_err_temporal = 'cx-err:CXER4618' // E_JOURNAL_TEMPORAL_INVALID

// Open-interval sentinels for the valid-at filter (absent bound = unbounded).
pub const jrn_vt_neg_inf = i64(-9223372036854775807) - 1
pub const jrn_vt_pos_inf = i64(9223372036854775807)

// jrn_temporal_project applies (optional) TX cut + (optional) valid-at
// projection over materialized entries. Returns (out, errnode, ok).
fn jrn_temporal_project(entries []cx.Node, has_cut bool, at_seq int, has_vt bool, vt_ns i64) ([]cx.Node, cx.Node, bool) {
	mut cut := []cx.Node{}
	for n in entries {
		if n.is_element() {
			if has_cut && jrn_entry_attr(n.element(), 'seq').int() > at_seq {
				continue
			}
			cut << n
		}
	}
	if !has_vt {
		return cut, jrn_null(), true
	}
	// Pass 1 — the collapse maps from the in-cut correctors. A corrector's
	// own later supersession never restores its target (dropped-ness is
	// membership in ANY in-cut correction's target set).
	mut dropped := map[string]bool{}
	mut clamps := map[string]i64{}
	for n in cut {
		if n.is_element() {
			sq := jrn_entry_attr(n.element(), 'seq')
			ev := jrn_entry_event(n.element())
			if ev.is_element() {
				for it in ev.element().items {
					if it.is_element() {
						if it.element().name != 'supersedes' {
							continue
						}
						h, _, hp := jrn_attr_lookup(it.element(), 'hash')
						r, rdt, rp := jrn_attr_lookup(it.element(), 'relation')
						if !hp || h == '' {
							return []cx.Node{}, mk_err(jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: supersedes missing hash= (seq ${sq})'), false
						}
						if !h.contains(':') {
							return []cx.Node{}, mk_err(jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: supersedes hash= is not a content address (seq ${sq})'), false
						}
						if !rp || rdt != 'atom' || r !in ['correction', 'amendment'] {
							return []cx.Node{}, mk_err(jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: relation must be the atom :correction or :amendment (seq ${sq})'), false
						}
						if r == 'correction' {
							dropped[h] = true
						} else {
							// :amendment closes the target at the amender's OWN
							// valid-from — absent, the close point is undefined.
							avf, avfdt, avfp := jrn_attr_lookup(ev.element(), 'valid-from')
							if !avfp || avfdt == 'null' {
								return []cx.Node{}, mk_err(jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: an :amendment requires its own valid-from (the close point) (seq ${sq})'), false
							}
							ns := jrn_vt_instant(avf) or {
								return []cx.Node{}, mk_err(jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: valid-from is not a date/datetime (seq ${sq})'), false
							}
							if h !in clamps || ns < clamps[h] {
								clamps[h] = ns
							}
						}
					}
				}
			}
		}
	}
	// Pass 2 — the valid-at filter over the surviving entries.
	mut out := []cx.Node{}
	for n in cut {
		if n.is_element() {
			hash := jrn_entry_attr(n.element(), 'hash')
			if hash in dropped {
				continue
			}
			sq := jrn_entry_attr(n.element(), 'seq')
			if !jrn_entry_has_event(n.element()) {
				out << n // shredded — unjudgeable, kept VISIBLE (L119)
				continue
			}
			ev := jrn_entry_event(n.element())
			if ev.is_element() {
				lo, mut hi, verr, vok := jrn_vt_bounds(ev.element(), 'seq ${sq}')
				if !vok {
					return []cx.Node{}, verr, false
				}
				if hash in clamps && clamps[hash] < hi {
					hi = clamps[hash]
				}
				if lo <= vt_ns && vt_ns < hi {
					out << n
				}
			} else {
				out << n // non-element payload — no vocabulary, valid always
			}
		}
	}
	return out, jrn_null(), true
}

// jrn_vt_bounds extracts the half-open [lo, hi) bounds from an element's
// valid-from/valid-to vocabulary (absent = unbounded). `label` names the
// offender in the CXER4618 refusal ('seq N' on chain walks, the verb name on
// direct calls). Returns (lo, hi, errnode, ok).
fn jrn_vt_bounds(e cx.Element, label string) (i64, i64, cx.Node, bool) {
	vf, vfdt, vfp := jrn_attr_lookup(e, 'valid-from')
	vt, vtdt, vtp := jrn_attr_lookup(e, 'valid-to')
	mut lo := jrn_vt_neg_inf
	mut hi := jrn_vt_pos_inf
	if vfp {
		if vfdt == 'null' {
			return 0, 0, mk_err(jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: valid-from is null — an open end is the ABSENT attribute (${label})'), false
		}
		lo = jrn_vt_instant(vf) or {
			return 0, 0, mk_err(jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: valid-from is not a date/datetime (${label})'), false
		}
	}
	if vtp {
		if vtdt == 'null' {
			return 0, 0, mk_err(jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: valid-to is null — an open end is the ABSENT attribute (${label})'), false
		}
		hi = jrn_vt_instant(vt) or {
			return 0, 0, mk_err(jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: valid-to is not a date/datetime (${label})'), false
		}
	}
	if vfp && vtp && lo >= hi {
		return 0, 0, mk_err(jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: valid-from must be before valid-to (half-open [from, to)) (${label})'), false
	}
	return lo, hi, jrn_null(), true
}

// jrn_bool builds a bool scalar node.
fn jrn_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

// ── the interval verbs — [$journal:overlaps] / [$journal:contains-instant]
//    (stream 8, L118: "interval builtins land with the vocabulary"). They
//    land as journal MODULE verbs, not §6.5 core builtins: the §6.5 tables
//    are CLOSED and identity-bearing (stream 5's builtin-set id hashes
//    them), and the vocabulary's home is journal §2.9. Both are PURE.

// jrn_overlaps: [$journal:overlaps $a $b] — do two vocabulary-bearing
// elements' half-open validity windows intersect?
fn jrn_overlaps(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: overlaps expects (element, element)')
	}
	a := args[0]
	b := args[1]
	if !a.is_element() || !b.is_element() {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: overlaps expects two vocabulary-bearing elements')
	}
	alo, ahi, aerr, aok := jrn_vt_bounds(a.element(), 'overlaps arg 1')
	if !aok {
		return aerr
	}
	blo, bhi, berr, bok := jrn_vt_bounds(b.element(), 'overlaps arg 2')
	if !bok {
		return berr
	}
	lo := if alo > blo { alo } else { blo }
	hi := if ahi < bhi { ahi } else { bhi }
	return jrn_bool(lo < hi)
}

// jrn_contains_instant: [$journal:contains-instant $a $t] — does the
// element's half-open validity window contain the instant?
fn jrn_contains_instant(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: contains-instant expects (element, instant)')
	}
	a := args[0]
	if !a.is_element() {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: contains-instant expects a vocabulary-bearing element')
	}
	ts := jrn_arg_str(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: contains-instant expects a date/datetime instant')
	}
	t := jrn_vt_instant(ts) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: contains-instant expects a date/datetime instant')
	}
	lo, hi, verr, vok := jrn_vt_bounds(a.element(), 'contains-instant')
	if !vok {
		return verr
	}
	return jrn_bool(lo <= t && t < hi)
}

// jrn_opt_valid_at reads opts.valid-at. Returns (present, ns, errnode, ok).
fn jrn_opt_valid_at(opts cx.Node) (bool, i64, cx.Node, bool) {
	if v := jrn_map_get(opts, 'valid-at') {
		ns := jrn_vt_instant(v) or {
			return true, 0, mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: valid-at is not a date/datetime'), false
		}
		return true, ns, jrn_null(), true
	}
	return false, 0, jrn_null(), true
}

// jrn_temporal_slice is the PURE projection verb over already-materialized
// entries (the fold-value twin): [$journal:temporal-slice $entries $opts].
fn jrn_temporal_slice(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: temporal-slice expects (entries, opts?)')
	}
	entries := iterate(args[0])
	opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	mut has_cut := false
	mut at := 0
	if v := jrn_map_get_int(opts, 'at-seq') {
		has_cut = true
		at = v
	}
	has_vt, vt_ns, verr, vok := jrn_opt_valid_at(opts)
	if !vok {
		return verr
	}
	out, errn, ok := jrn_temporal_project(entries, has_cut, at, has_vt, vt_ns)
	if !ok {
		return errn
	}
	if out.len == 0 {
		return jrn_empty()
	}
	return jrn_seq(out)
}

// ── §3.9 the upcaster seam — {upcast: $chain} (stream 21, L146/L151) ────────
//
// Upcasters are PURE entry→entry projections composed at the SAME pre-fold
// seam as the §3.8 bitemporal read — the chain is caller-supplied (one pure
// def; its Tier-1 source address is its trust identity, the stream-5 dual
// form) and the journal recognizes the seam, never the domain. Order is
// upcast THEN the temporal projection: an upcaster may synthesize §2.9
// valid-time vocabulary for entries that predate it. The chain sees the
// hydrated [entry] and returns an [entry] whose PAYLOAD it may rewrite —
// the envelope is the journal's: the seam carries the original envelope and
// non-event children forward and takes ONLY the [event] child of the chain's
// output; an output that is not an [entry], drops the payload, or rewrites
// the identity pair (seq=, hash=) refuses CXER4642 loudly. An entry the
// chain refuses (an [err] return or raise) is CXER4641 at fold time —
// naming seq, hash, and the declared schema= (§2.10) — never absence, never
// a skip (L151). Event-less (shredded) entries pass through WITHOUT chain
// application, exactly as the §3.8 projection keeps them (L119).

const jrn_err_upcast_uncovered = 'cx-err:CXER4641' // E_JOURNAL_UPCAST_UNCOVERED
const jrn_err_upcast_invalid = 'cx-err:CXER4642' // E_JOURNAL_UPCAST_INVALID
const jrn_err_fold_id = 'cx-err:CXER4640' // E_JOURNAL_FOLD_ID_MISMATCH (L147)

// jrn_entry_schema reads the declared payload-schema identity (the §2.10
// reserved `schema=` attribute) off a hydrated entry's element-shaped event
// payload; '' when undeclared or not element-shaped.
pub fn jrn_entry_schema(e cx.Element) string {
	ev := jrn_entry_event(e)
	if ev.is_element() {
		s, _, p := jrn_attr_lookup(ev.element(), 'schema')
		if p {
			return s
		}
	}
	return ''
}

// jrn_err_text reads the message= off an [err] VALUE (mk_err shape) for
// re-wrapping in the seam's own refusal.
fn jrn_err_text(n cx.Node) string {
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == 'message' {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

// jrn_upcast_label names an entry for the CXER4641/4642 refusals: seq, hash,
// and the declared schema (or its visible absence).
fn jrn_upcast_label(e cx.Element) string {
	sq := jrn_entry_attr(e, 'seq')
	h := jrn_entry_attr(e, 'hash')
	sch := jrn_entry_schema(e)
	if sch == '' {
		return 'seq ${sq}, hash ${h}, schema undeclared'
	}
	return 'seq ${sq}, hash ${h}, schema ${sch}'
}

// ── the derived chain (RULED: SEA-1g) — [schema-lineage]+[derived] as the
// chain value, applied natively. The mechanical translators `cx schema
// compat` derives (schema.md §16.5.2) ride the Lane-2 claim as DATA (a
// generated pure def cannot spell a lossless rewrite — [?modify] is ruled
// impure, code.md §6.5.0); the seam applies the closed rule vocabulary
// (set-default / rename-attr / drop-attr / rename-elem / drop-elem) with
// lossless field-level surgery. Chain-wise discriminator (SEA-1b): an entry
// declaring schema= UNKNOWN to the claim set refuses (→ CXER4641); no
// declared schema passes through; each claim applies exactly where the
// entry's current address equals its [from], restamping to its [to]. The
// fn-chain surface is byte-identically untouched.

const jrn_derived_rule_names = ['set-default', 'rename-attr', 'drop-attr', 'rename-elem',
	'drop-elem']

// jrn_chain_derived_claims: the chain value as derived-form claims — one
// [schema-lineage] element or a sequence of them (lineage-path's output
// shape). Empty when the chain is not the derived form (a fn chain).
fn jrn_chain_derived_claims(chain cx.Node) []cx.Element {
	items := iterate(chain)
	mut out := []cx.Element{}
	for n in items {
		if n.is_element() && n.element().name == 'schema-lineage' {
			out << n.element()
		} else {
			return []cx.Element{}
		}
	}
	return out
}

// jrn_claim_derived: the claim's [derived …] rules child.
fn jrn_claim_derived(c cx.Element) ?cx.Element {
	for it in c.items {
		if it.is_element() && it.element().name == 'derived' {
			return *it.element()
		}
	}
	return none
}

// jrn_chain_check validates a chain value at every engagement site: the
// derived form is structure-checked (fail-closed); a fn chain is held to the
// §2.7 purity bar exactly as before.
fn jrn_chain_check(chain cx.Node, mut env MatchEnv) ?cx.Node {
	claims := jrn_chain_derived_claims(chain)
	if claims.len == 0 {
		return jrn_assert_pure(chain, mut env)
	}
	for i, c in claims {
		edge, celem := jrn_lineage_parse(cx.mk_element(c), i) or {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: derived chain: ${err.msg()}')
		}
		_ = edge
		_ = celem
		d := jrn_claim_derived(c) or {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: derived chain: claim ${
				i + 1} carries no [derived] rules — a hand-written upcaster is a fn chain, never guessed from a claim (SEA-1g)')
		}
		for it in d.items {
			if it.is_element() {
				if it.element().name !in jrn_derived_rule_names {
					return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: derived chain: unknown rule [${it.element().name}] — the closed vocabulary is set-default / rename-attr / drop-attr / rename-elem / drop-elem')
				}
			}
		}
	}
	return none
}

// jrn_elem_attr_txt reads one attribute's text off an element ('' absent).
fn jrn_elem_attr_txt(e cx.Element, name string) string {
	for a in e.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return ''
}

// jrn_derived_attr materializes a [set-default] value as a typed attribute
// (vtype = the schema-declared type of the defaulted field).
fn jrn_derived_attr(name string, v string, vt string) cx.Attribute {
	if vt in ['i8', 'i16', 'i32', 'i64', 'int', 'u8', 'u16', 'u32', 'u64'] {
		return cx.new_attribute(name, cx.sv_of(v.i64()), cx.AttributeMeta{})
	}
	if vt in ['f16', 'f32', 'f64', 'float'] {
		return cx.new_attribute(name, cx.sv_of(v.f64()), cx.AttributeMeta{})
	}
	if vt == 'bool' {
		return cx.new_attribute(name, cx.sv_of(v == 'true'), cx.AttributeMeta{})
	}
	if vt == 'atom' {
		av := if v.starts_with(':') { v[1..] } else { v }
		return cx.new_attribute(name, cx.sv_of(av), cx.AttributeMeta{
			data_type: ?string('atom')
		})
	}
	return cx.new_attribute(name, cx.sv_of(v), cx.AttributeMeta{})
}

// jrn_payload_put_attr sets/replaces one attribute on the payload element.
fn jrn_payload_put_attr(p cx.Element, na cx.Attribute) cx.Element {
	mut attrs := []cx.Attribute{cap: p.attrs.len + 1}
	mut done := false
	for a in p.attrs {
		if a.name == na.name {
			attrs << na
			done = true
		} else {
			attrs << a
		}
	}
	if !done {
		attrs << na
	}
	return cx.Element{
		name:  p.name
		attrs: attrs
		items: p.items
	}
}

// jrn_apply_derived_rules applies one claim's [derived] rules to the payload
// element — lossless field-level surgery: everything not named by a rule
// rides through untouched (SEA-1b).
fn jrn_apply_derived_rules(payload cx.Element, d cx.Element) cx.Element {
	mut p := payload
	for it in d.items {
		if it.is_element() {
			match it.element().name {
				'set-default' {
					an := jrn_elem_attr_txt(it.element(), 'attr')
					if an != '' {
						_, _, present := jrn_attr_lookup(p, an)
						if !present {
							p = jrn_payload_put_attr(p, jrn_derived_attr(an, jrn_elem_attr_txt(it.element(),
								'value'), jrn_elem_attr_txt(it.element(), 'vtype')))
						}
					}
				}
				'rename-attr' {
					from := jrn_elem_attr_txt(it.element(), 'from')
					to := jrn_elem_attr_txt(it.element(), 'to')
					if from != '' && to != '' {
						mut attrs := []cx.Attribute{cap: p.attrs.len}
						for a in p.attrs {
							if a.name == from {
								attrs << cx.Attribute{
									...a
									name: to
								}
							} else {
								attrs << a
							}
						}
						p = cx.Element{
							name:  p.name
							attrs: attrs
							items: p.items
						}
					}
				}
				'drop-attr' {
					an := jrn_elem_attr_txt(it.element(), 'attr')
					if an != '' {
						mut attrs := []cx.Attribute{cap: p.attrs.len}
						for a in p.attrs {
							if a.name == an {
								continue
							}
							attrs << a
						}
						p = cx.Element{
							name:  p.name
							attrs: attrs
							items: p.items
						}
					}
				}
				'rename-elem' {
					from := jrn_elem_attr_txt(it.element(), 'from')
					to := jrn_elem_attr_txt(it.element(), 'to')
					if from != '' && to != '' {
						mut kids := []cx.Node{cap: p.items.len}
						for k in p.items {
							if k.is_element() && k.element().name == from {
								kids << cx.mk_element(cx.Element{
									name:  to
									attrs: k.element().attrs
									items: k.element().items
								})
							} else {
								kids << k
							}
						}
						p = cx.Element{
							name:  p.name
							attrs: p.attrs
							items: kids
						}
					}
				}
				'drop-elem' {
					en := jrn_elem_attr_txt(it.element(), 'elem')
					if en != '' {
						mut kids := []cx.Node{cap: p.items.len}
						for k in p.items {
							if k.is_element() && k.element().name == en {
								continue
							}
							kids << k
						}
						p = cx.Element{
							name:  p.name
							attrs: p.attrs
							items: kids
						}
					}
				}
				else {}
			}
		}
	}
	return p
}

// jrn_upcast_apply_derived applies a derived claim chain to one hydrated
// entry: the SEA-1b chain-wise discriminator + native rule application.
// Same (out, errcode, reason) contract as jrn_upcast_raw.
fn jrn_upcast_apply_derived(entry cx.Element, claims []cx.Element) (cx.Node, string, string) {
	ev := jrn_entry_event(entry)
	if !ev.is_element() {
		return cx.mk_element(entry), '', '' // non-element payload declares no schema=
	}
	mut payload := *ev.element()
	sch, _, has_sch := jrn_attr_lookup(payload, 'schema')
	if !has_sch || sch == '' {
		return cx.mk_element(entry), '', '' // no claim to translate — passes (SEA-1b)
	}
	mut known := map[string]bool{}
	for c in claims {
		known[jrn_lineage_child_text(c, 'from') or { '' }] = true
		known[jrn_lineage_child_text(c, 'to') or { '' }] = true
	}
	if sch !in known {
		return jrn_null(), jrn_err_upcast_uncovered, 'entry declares a schema the derived chain does not relate (${sch})'
	}
	mut cur := sch
	mut changed := false
	for c in claims {
		from := jrn_lineage_child_text(c, 'from') or { '' }
		if from != cur {
			continue
		}
		to := jrn_lineage_child_text(c, 'to') or { '' }
		if d := jrn_claim_derived(c) {
			payload = jrn_apply_derived_rules(payload, d)
		}
		payload = jrn_payload_put_attr(payload, cx.new_attribute('schema', cx.sv_of(to),
			cx.AttributeMeta{}))
		cur = to
		changed = true
	}
	if !changed {
		return cx.mk_element(entry), '', '' // already at the chain's terminal address
	}
	mut items := []cx.Node{cap: entry.items.len}
	for it in entry.items {
		if it.is_element() && it.element().name == 'event' {
			items << cx.mk_element(cx.Element{
				name:  it.element().name
				attrs: it.element().attrs
				items: [cx.mk_element(payload)]
			})
		} else {
			items << it
		}
	}
	return cx.mk_element(cx.Element{
		name:  entry.name
		attrs: entry.attrs
		items: items
	}), '', ''
}

// jrn_upcast_raw applies the chain to one hydrated entry and re-assembles the
// result on the ORIGINAL envelope. Returns (out, errcode, reason) — errcode
// '' on success; jrn_err_upcast_uncovered/_invalid with the BARE reason
// otherwise (the fold seam wraps it into an [err]; the coverage pre-flight
// turns it into a finding).
fn jrn_upcast_raw(entry cx.Element, chain cx.Node, mut env MatchEnv) (cx.Node, string, string) {
	dclaims := jrn_chain_derived_claims(chain)
	if dclaims.len > 0 {
		return jrn_upcast_apply_derived(entry, dclaims)
	}
	r := apply_fn_value(chain, [cx.mk_element(entry)], mut env) or {
		return jrn_null(), jrn_err_upcast_uncovered, err.msg()
	}
	if is_err_value(r) {
		return jrn_null(), jrn_err_upcast_uncovered, jrn_err_text(r)
	}
	if r.is_element() {
		if r.element().name != 'entry' {
			return jrn_null(), jrn_err_upcast_invalid, 'the chain must return an [entry]'
		}
		if jrn_entry_attr(r.element(), 'seq') != jrn_entry_attr(entry, 'seq')
			|| jrn_entry_attr(r.element(), 'hash') != jrn_entry_attr(entry, 'hash') {
			return jrn_null(), jrn_err_upcast_invalid, "the envelope is the journal's — the chain rewrote seq=/hash="
		}
		if !jrn_entry_has_event(r.element()) || !jrn_entry_event(r.element()).is_element() {
			return jrn_null(), jrn_err_upcast_invalid, 'the chain dropped the [event] payload — an upcaster never shreds'
		}
		// Original envelope + non-event children carried forward; the chain's
		// output supplies the [event] wrapper (payload) only.
		mut items := []cx.Node{cap: entry.items.len}
		for it in entry.items {
			if it.is_element() && it.element().name == 'event' {
				for rit in r.element().items {
					if rit.is_element() && rit.element().name == 'event' {
						items << rit
					}
				}
			} else {
				items << it
			}
		}
		return cx.mk_element(cx.Element{
			name:  entry.name
			attrs: entry.attrs
			items: items
		}), '', ''
	}
	return jrn_null(), jrn_err_upcast_invalid, 'the chain must return an [entry]'
}

// jrn_upcast_one is the fold-seam form: jrn_upcast_raw wrapped into a loud
// typed [err] naming the entry (L151 — never absence, never a skip).
fn jrn_upcast_one(entry cx.Element, chain cx.Node, mut env MatchEnv) (cx.Node, cx.Node, bool) {
	out, ecode, reason := jrn_upcast_raw(entry, chain, mut env)
	if ecode == '' {
		return out, jrn_null(), true
	}
	if ecode == jrn_err_upcast_uncovered {
		return jrn_null(), mk_err(ecode, 'E_JOURNAL_UPCAST_UNCOVERED: no upcaster covers entry (${jrn_upcast_label(entry)}): ${reason}'), false
	}
	return jrn_null(), mk_err(ecode, 'E_JOURNAL_UPCAST_INVALID: ${reason} (${jrn_upcast_label(entry)})'), false
}

// jrn_cov_finding builds one coverage finding (:uncovered-entry /
// :upcast-invalid) — seq + hash + the declared schema= made visible.
fn jrn_cov_finding(kind string, stream string, e cx.Element, reason string) cx.Node {
	mut attrs := [
		cx.Attribute{
			name:  'kind'
			value: cx.sv_of(':${kind}')
		},
	]
	if !jrn_is_default(stream) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'seq'
		value: cx.sv_of(i64(jrn_entry_attr(e, 'seq').int()))
	}
	attrs << cx.Attribute{
		name:  'hash'
		value: cx.sv_of(jrn_entry_attr(e, 'hash'))
	}
	sch := jrn_entry_schema(e)
	if sch != '' {
		attrs << cx.Attribute{
			name:  'schema'
			value: cx.sv_of(sch)
		}
	}
	if reason != '' {
		attrs << cx.Attribute{
			name:  'reason'
			value: cx.sv_of(reason)
		}
	}
	return cx.mk_element(cx.Element{
		name:  'finding'
		attrs: attrs
	})
}

// jrn_cov_check dry-applies the chain to one entry, appending a coverage
// finding on refusal — findings, never aborts (the L151 pre-flight).
fn jrn_cov_check(n cx.Node, stream string, chain cx.Node, mut findings []cx.Node, mut env MatchEnv) {
	if n.is_element() {
		if !jrn_entry_has_event(n.element()) {
			return // shredded — counted erased= by the linkage walk (L119)
		}
		_, ecode, reason := jrn_upcast_raw(n.element(), chain, mut env)
		if ecode == '' {
			return
		}
		kind := if ecode == jrn_err_upcast_invalid { 'upcast-invalid' } else { 'uncovered-entry' }
		findings << jrn_cov_finding(kind, stream, n.element(), reason)
	}
}

// jrn_cov_scan applies the chain over one stream's retained entries — the
// same entries the fold would see.
fn jrn_cov_scan(j &Journal, stream string, chain cx.Node, mut findings []cx.Node, mut env MatchEnv) {
	if jrn_is_default(stream) {
		for n in jrn_collect_range(j, j.base_seq + 1, j.head_seq) {
			jrn_cov_check(n, stream, chain, mut findings, mut env)
		}
		return
	}
	st := jrn_named_get(j, stream) or { return }
	for entry in jrn_state_collect_range_of(j, stream, st, st.base_seq + 1, st.head_seq) {
		jrn_cov_check(entry, stream, chain, mut findings, mut env)
	}
}

// jrn_upcast_entries maps the chain over materialized entries — the generic
// pure entry-seq → entry-seq stage ahead of the reducer. Event-less entries
// pass through untouched; non-element items pass through unchanged.
fn jrn_upcast_entries(entries []cx.Node, chain cx.Node, mut env MatchEnv) ([]cx.Node, cx.Node, bool) {
	mut out := []cx.Node{cap: entries.len}
	for n in entries {
		if n.is_element() {
			if !jrn_entry_has_event(n.element()) {
				out << n // shredded — unjudgeable, kept VISIBLE (L119)
				continue
			}
			u, errn, ok := jrn_upcast_one(n.element(), chain, mut env)
			if !ok {
				return []cx.Node{}, errn, false
			}
			out << u
		} else {
			out << n
		}
	}
	return out, jrn_null(), true
}

// jrn_upcast_stage is the composition point the fold surfaces call: the
// upcast stage when a chain is engaged, the identity stage otherwise —
// always ahead of the §3.8 projection (upcast THEN valid-time, L146).
fn jrn_upcast_stage(entries []cx.Node, has_up bool, chain cx.Node, mut env MatchEnv) ([]cx.Node, cx.Node, bool) {
	if !has_up {
		return entries, jrn_null(), true
	}
	return jrn_upcast_entries(entries, chain, mut env)
}

// jrn_upcast is the PURE seam verb over already-materialized entries (the
// temporal-slice twin): [$journal:upcast $entries $chain].
fn jrn_upcast(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: upcast expects (entries, chain)')
	}
	chain := args[1]
	if e := jrn_chain_check(chain, mut env) {
		return e
	}
	entries := iterate(args[0])
	out, errn, ok := jrn_upcast_entries(entries, chain, mut env)
	if !ok {
		return errn
	}
	if out.len == 0 {
		return jrn_empty()
	}
	return jrn_seq(out)
}

// ── §3.9 the lineage load — [schema-lineage] claims → a chain (stream 21) ───
//
// The lineage graph is a set of Lane-2 [schema-lineage [from A] [to B]
// [relation :additive|:narrowing|:split|:merge] [upcaster …]] claim VALUES
// (L149 — the type-binding shape; endpoints are schema CONTENT ADDRESSES,
// never version strings). lineage-path is the REGISTRY LOAD: it validates
// the whole graph fail-closed — a duplicate edge, a cycle, or ANY pair of
// endpoints admitting two paths refuses CXER4643 (an ambiguous graph must
// never silently pick a chain) — then returns the claims along the UNIQUE
// from→to path in composition order. No path between the asked endpoints
// is CXER4644 (loud — the pre-execution twin of the seam's CXER4641).
// Malformed claims are the caller's args: CXER4610.

const jrn_err_lineage_ambiguous = 'cx-err:CXER4643' // E_JOURNAL_LINEAGE_AMBIGUOUS
const jrn_err_lineage_no_path = 'cx-err:CXER4644' // E_JOURNAL_LINEAGE_NO_PATH

const jrn_lineage_relations = ['additive', 'narrowing', 'split', 'merge']

// jrn_lineage_child_text reads a claim child's scalar/text content.
fn jrn_lineage_child_text(e cx.Element, name string) ?string {
	for it in e.items {
		if it.is_element() && it.element().name == name {
			if it.element().items.len > 0 {
				v := it.element().items[0]
				if v.is_scalar_node() {
					return cx.scalar_value_str_public(v.scalar_node().value)
				}
				if v.is_text_node() {
					return v.text_node().value
				}
			}
			return none
		}
	}
	return none
}

struct JrnLineageEdge {
	from string
	to   string
	idx  int
}

// jrn_lineage_parse validates one claim element and returns its edge.
fn jrn_lineage_parse(n cx.Node, idx int) !(JrnLineageEdge, cx.Element) {
	if !n.is_element() {
		return error('claim ${idx + 1} is not a [schema-lineage] element')
	}
	e := n.element()
	if e.name != 'schema-lineage' {
		return error('claim ${idx + 1} is not a [schema-lineage] element (got [${e.name}])')
	}
	from := jrn_lineage_child_text(e, 'from') or {
		return error('claim ${idx + 1} missing [from <address>]')
	}
	to := jrn_lineage_child_text(e, 'to') or {
		return error('claim ${idx + 1} missing [to <address>]')
	}
	if !from.contains(':') || !to.contains(':') {
		return error('claim ${idx + 1} endpoints must be content addresses')
	}
	rel := jrn_lineage_child_text(e, 'relation') or {
		return error('claim ${idx + 1} missing [relation :additive|:narrowing|:split|:merge]')
	}
	if rel !in jrn_lineage_relations {
		return error('claim ${idx + 1} relation must be :additive, :narrowing, :split, or :merge (got ${rel})')
	}
	return JrnLineageEdge{
		from: from
		to:   to
		idx:  idx
	}, *e
}

// jrn_lineage_count_paths counts simple from→to walks on a DAG (bounded by
// the cycle check having already passed).
fn jrn_lineage_count_paths(adj map[string][]string, from string, to string) int {
	if from == to {
		return 1
	}
	mut total := 0
	for nxt in adj[from] {
		total += jrn_lineage_count_paths(adj, nxt, to)
		if total > 1 {
			return total // early out — two is already ambiguous
		}
	}
	return total
}

// jrn_lineage_has_cycle DFS-colors the graph.
fn jrn_lineage_has_cycle(adj map[string][]string, node string, mut state map[string]int) bool {
	state[node] = 1
	for nxt in adj[node] {
		st := state[nxt]
		if st == 1 {
			return true
		}
		if st == 0 && jrn_lineage_has_cycle(adj, nxt, mut state) {
			return true
		}
	}
	state[node] = 2
	return false
}

// jrn_lineage_path is the pure load verb:
// [$journal:lineage-path $claims $from $to].
pub fn jrn_lineage_path(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: lineage-path expects (claims, from, to)')
	}
	from_q := jrn_arg_str(args[1]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: lineage-path from must be a schema address')
	}
	to_q := jrn_arg_str(args[2]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: lineage-path to must be a schema address')
	}
	claims := iterate(args[0])
	mut edges := []JrnLineageEdge{}
	mut claim_elems := []cx.Element{}
	mut adj := map[string][]string{}
	mut seen_edge := map[string]bool{}
	mut nodes := map[string]bool{}
	for i, n in claims {
		edge, elem := jrn_lineage_parse(n, i) or {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: ${err.msg()}')
		}
		key := '${edge.from} -> ${edge.to}'
		if key in seen_edge {
			return mk_err(jrn_err_lineage_ambiguous, 'E_JOURNAL_LINEAGE_AMBIGUOUS: two claims relate ${key} — an ambiguous graph is rejected at load, fail-closed')
		}
		seen_edge[key] = true
		adj[edge.from] << edge.to
		nodes[edge.from] = true
		nodes[edge.to] = true
		edges << edge
		claim_elems << elem
	}
	// Cycles first (they would defeat simple-path counting), then the
	// global unique-path invariant: EVERY pair, not just the asked one.
	mut state := map[string]int{}
	for node, _ in nodes {
		if state[node] == 0 {
			if jrn_lineage_has_cycle(adj, node, mut state) {
				return mk_err(jrn_err_lineage_ambiguous, 'E_JOURNAL_LINEAGE_AMBIGUOUS: the lineage graph has a cycle — evolution is a DAG; rejected at load, fail-closed')
			}
		}
	}
	for u, _ in nodes {
		for w, _ in nodes {
			if u != w && jrn_lineage_count_paths(adj, u, w) > 1 {
				return mk_err(jrn_err_lineage_ambiguous, 'E_JOURNAL_LINEAGE_AMBIGUOUS: two paths relate ${u} -> ${w} — an ambiguous graph is rejected at load, fail-closed')
			}
		}
	}
	if from_q == to_q {
		return jrn_empty() // the identity chain — nothing to compose
	}
	// The unique walk, collecting claims in composition order.
	mut out := []cx.Node{}
	mut cur := from_q
	for cur != to_q {
		mut advanced := false
		for i, edge in edges {
			if edge.from == cur {
				if jrn_lineage_count_paths(adj, edge.to, to_q) > 0 || edge.to == to_q {
					out << cx.mk_element(claim_elems[i])
					cur = edge.to
					advanced = true
					break
				}
			}
		}
		if !advanced {
			return mk_err(jrn_err_lineage_no_path, 'E_JOURNAL_LINEAGE_NO_PATH: no lineage path relates ${from_q} -> ${to_q} — the graph does not cover this evolution')
		}
	}
	return jrn_seq(out)
}

// ── snapshot machinery (shared between env + env-free verbs) ───────────────

// jrn_snapshot_canonical builds the signed bytes: (state + at-seq + anchor +
// algo) canonical.
fn jrn_snapshot_canonical(state cx.Node, at_seq int, stream string, anchor string, algo string, fold_id string) string {
	mut attrs := [
		cx.Attribute{
			name:  'at-seq'
			value: cx.sv_of(i64(at_seq))
		},
	]
	// stream bound into the signed bytes for non-default streams only (omitted
	// when :default → default snapshot signatures are byte-identical, §2.1.1).
	if !jrn_is_default(stream) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'anchor-hash'
		value: cx.sv_of(anchor)
	}
	attrs << cx.Attribute{
		name:  'hash-algo'
		value: cx.sv_of(algo)
	}
	// fold-id fills the §4.8 RESERVED signed-preimage slot (I1 epoch, audit
	// C1; stream 21 L147): omitted while unset, so pre-stream-21 snapshot
	// signatures are byte-identical.
	if fold_id != '' {
		attrs << cx.Attribute{
			name:  'fold-id'
			value: cx.sv_of(fold_id)
		}
	}
	rec := cx.mk_element(cx.Element{
		name:  'snapshot-canonical'
		attrs: attrs
		items: [state]
	})
	return render_canonical(rec)
}

// jrn_sign signs the canonical snapshot bytes with the ed25519 seed (a crypto
// key handle = 32-byte seed bytes). Composes crypto.ed25519 (the same RFC-8032
// engine cx-stdlib/crypto exposes — journal adds no signing primitive, §4.8).
fn jrn_sign(canonical string, seed []u8) ?string {
	if seed.len != 32 {
		return none
	}
	priv := ed25519.new_key_from_seed(seed)
	sig := priv.sign(canonical.bytes()) or { return none }
	return sig.hex()
}

fn jrn_snapshot_verify_sig(canonical string, sig_hex string, pub_bytes []u8) bool {
	sig := jrn_hex_to_bytes(sig_hex) or { return false }
	if pub_bytes.len != 32 || sig.len != 64 {
		return false
	}
	ok := ed25519.verify(ed25519.PublicKey(pub_bytes), canonical.bytes(), sig) or { return false }
	return ok
}

fn jrn_hex_to_bytes(s string) ?[]u8 {
	if s.len % 2 != 0 {
		return none
	}
	mut out := []u8{cap: s.len / 2}
	for i := 0; i < s.len; i += 2 {
		hi := jrn_hex_nibble(s[i]) or { return none }
		lo := jrn_hex_nibble(s[i + 1]) or { return none }
		out << u8(hi * 16 + lo)
	}
	return out
}

fn jrn_hex_nibble(c u8) ?int {
	if c >= `0` && c <= `9` {
		return int(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return int(c - `a` + 10)
	}
	if c >= `A` && c <= `F` {
		return int(c - `A` + 10)
	}
	return none
}

// jrn_build_snapshot builds the [snapshot …] value. `signer` (S6.4, §4.8) is
// the UNSIGNED outer hint — recorded alongside sig-algo=/signature= on signed
// snapshots only, never part of the frozen snapshot-canonical preimage.
fn jrn_build_snapshot(tenant string, at_seq int, stream string, anchor string, algo string, fold_id string, signed bool, sig_hex string, pub_hex string, signer string, state cx.Node) cx.Node {
	mut attrs := [
		cx.Attribute{
			name:  'tenant'
			value: cx.sv_of(tenant)
		},
		cx.Attribute{
			name:  'at-seq'
			value: cx.sv_of(i64(at_seq))
		},
	]
	if !jrn_is_default(stream) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'anchor-hash'
		value: cx.sv_of(anchor)
	}
	attrs << cx.Attribute{
		name:  'hash-algo'
		value: cx.sv_of(algo)
	}
	if fold_id != '' {
		attrs << cx.Attribute{
			name:  'fold-id'
			value: cx.sv_of(fold_id)
		}
	}
	if signed {
		attrs << cx.Attribute{
			name:  'sig-algo'
			value: cx.sv_of('ed25519')
		}
		attrs << cx.Attribute{
			name:  'signature'
			value: cx.sv_of(sig_hex)
		}
		attrs << cx.Attribute{
			name:  'verify-key'
			value: cx.sv_of(pub_hex)
		}
		if signer != '' {
			attrs << cx.Attribute{
				name:  'signer'
				value: cx.sv_of(signer)
			}
		}
	} else {
		attrs << cx.Attribute{
			name:  'sig-algo'
			value: cx.sv_of('none')
		}
	}
	return cx.mk_element(cx.Element{
		name:  'snapshot'
		attrs: attrs
		items: [
			cx.mk_element(cx.Element{
				name:  'state'
				items: [state]
			}),
		]
	})
}

fn jrn_snapshot_state(snap cx.Element) cx.Node {
	for it in snap.items {
		if it.is_element() {
			if it.element().name == 'state' {
				if it.element().items.len == 1 {
					return it.element().items[0]
				}
				return jrn_seq(it.element().items.clone())
			}
		}
	}
	return jrn_null()
}

fn jrn_snapshot_attr(snap cx.Element, name string) string {
	for a in snap.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return ''
}

// jrn_snapshot_check validates a [snapshot] against the chain + its signature.
// Returns (valid, reason). reason is '' on valid, else the finding reason.
fn jrn_snapshot_check(j &Journal, snap cx.Element) (bool, string) {
	at_seq := jrn_snapshot_attr(snap, 'at-seq').int()
	anchor := jrn_snapshot_attr(snap, 'anchor-hash')
	algo := jrn_snapshot_attr(snap, 'hash-algo')
	stream := jrn_snapshot_attr(snap, 'stream') // '' → default (§2.1.1)
	if algo != '' && algo != j.hash_algo {
		return false, 'algo-mismatch'
	}
	// anchor-hash must equal the live hash of entry at-seq, on the snapshot's stream.
	live := if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return false, 'anchor-mismatch' }
		jrn_state_live_hash(j, stream, st, at_seq)
	} else {
		jrn_live_hash(j, at_seq)
	}
	if live == '' || live != anchor {
		return false, 'anchor-mismatch'
	}
	sig_algo := jrn_snapshot_attr(snap, 'sig-algo')
	if sig_algo == 'none' || sig_algo == '' {
		if jrn_snapshot_attr(snap, 'signature') != '' {
			// A signature riding the snapshot with its suite tag stripped
			// (or tagged none) is the L36 downgrade attack, not the unsigned
			// tier (crypto_agility §1.4, #691 §10) — fail closed.
			return false, 'unsupported-suite'
		}
		// unsigned: anchor-only validity, a valid=true caveat (§3.7).
		return true, 'unsigned'
	}
	// I1 stream 19 (L36/#702): FAIL CLOSED on any suite the registry does
	// not verify — never a fall-through attempt with the wrong primitive
	// (the check previously assumed ed25519 whatever the attr said).
	cx.cx_suite_verify_gate(sig_algo) or { return false, 'unsupported-suite' }
	state := jrn_snapshot_state(snap)
	canonical := jrn_snapshot_canonical(state, at_seq, stream, anchor, algo,
		jrn_snapshot_attr(snap, 'fold-id'))
	sig_hex := jrn_snapshot_attr(snap, 'signature')
	// S6.4 key resolution (§3.7/§4.8): a signer= outer hint, when present,
	// is the ONLY key source — resolved offline from the self-describing DID
	// (did:key/did:peer:0), never from the unsigned verify-key= field. A
	// mismatched signer/key therefore fails the signature check below; an
	// unresolvable signer is its own finding. Absent signer, the pre-S6.4
	// verify-key= path is unchanged.
	signer := jrn_snapshot_attr(snap, 'signer')
	pub_bytes := if signer != '' {
		did_key_bytes(signer) or { return false, 'signer-unresolvable' }
	} else {
		pub_hex := jrn_snapshot_attr(snap, 'verify-key')
		jrn_hex_to_bytes(pub_hex) or { return false, 'signature-invalid' }
	}
	if !jrn_snapshot_verify_sig(canonical, sig_hex, pub_bytes) {
		return false, 'signature-invalid'
	}
	return true, ''
}

fn jrn_snapshot_verification(valid bool, reason string, at_seq int) cx.Node {
	mut attrs := [
		cx.Attribute{
			name:  'valid'
			value: cx.sv_of(valid)
		},
		cx.Attribute{
			name:  'at-seq'
			value: cx.sv_of(i64(at_seq))
		},
	]
	if reason != '' {
		attrs << cx.Attribute{
			name:  'reason'
			value: cx.sv_of(':' + reason)
		}
	}
	return cx.mk_element(cx.Element{
		name:  'snapshot-verification'
		attrs: attrs
	})
}

// ── §3.7 multi-stream: the tenant SET snapshot (stream 7 W6, #679) ────────
//
// A tenant snapshot (no stream=) over a journal WITH named streams records
// the SET of stream heads {(stream, at-seq, anchor-hash)} plus each member's
// folded state, under ONE signature — the verifiable multi-stream READ
// coordinate (`:at-head-set` — the CUT is taken under the journal op funnel,
// one instant across all streams). The tenant-wide composition of the member
// states stays the CALLER's (§3.4 — the journal cannot merge opaque user
// states); `fold-slice` seeded by a member's state consumes a member.
// The set preimage is a NEW synthetic element (`snapshot-set-canonical`) —
// ADDITIVE: every existing single-stream preimage is byte-unmoved (§4.8).

// jrn_set_member builds one [h (stream=)? at-seq= anchor-hash= [state V]]
// member — shared verbatim by the canonical (signed bytes) and the artifact,
// so verify re-renders the artifact's own members byte-identically.
fn jrn_set_member(stream string, at_seq int, anchor string, state cx.Node) cx.Element {
	mut attrs := []cx.Attribute{}
	if !jrn_is_default(stream) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'at-seq'
		value: cx.sv_of(i64(at_seq))
	}
	attrs << cx.Attribute{
		name:  'anchor-hash'
		value: cx.sv_of(anchor)
	}
	return cx.Element{
		name:  'h'
		attrs: attrs
		items: [
			cx.mk_element(cx.Element{
				name:  'state'
				items: [state]
			}),
		]
	}
}

// jrn_snapshot_set_canonical renders the signed bytes of a SET snapshot:
// [snapshot-set-canonical hash-algo=A [h …]…] — members in build order
// (default chain first, then named streams sorted by name).
fn jrn_snapshot_set_canonical(members []cx.Element, algo string) string {
	mut items := []cx.Node{}
	for m in members {
		items << cx.mk_element(m)
	}
	rec := cx.mk_element(cx.Element{
		name:  'snapshot-set-canonical'
		attrs: [
			cx.Attribute{
				name:  'hash-algo'
				value: cx.sv_of(algo)
			},
		]
		items: items
	})
	return render_canonical(rec)
}

// jrn_snapshot_is_set reports the set form (discriminated by [h] members).
fn jrn_snapshot_is_set(snap cx.Element) bool {
	for it in snap.items {
		if it.is_element() && it.element().name == 'h' {
			return true
		}
	}
	return false
}

fn jrn_snapshot_members(snap cx.Element) []cx.Element {
	mut out := []cx.Element{}
	for it in snap.items {
		if it.is_element() && it.element().name == 'h' {
			out << it.element()
		}
	}
	return out
}

// jrn_snapshot_set_verification builds the SET-form finding.
fn jrn_snapshot_set_verification(valid bool, reason string, stream string) cx.Node {
	mut attrs := [
		cx.Attribute{
			name:  'valid'
			value: cx.sv_of(valid)
		},
		cx.Attribute{
			name:  'form'
			value: cx.sv_of('set')
		},
	]
	if stream != '' {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	if reason != '' {
		attrs << cx.Attribute{
			name:  'reason'
			value: cx.sv_of(':' + reason)
		}
	}
	return cx.mk_element(cx.Element{
		name:  'snapshot-verification'
		attrs: attrs
	})
}

// jrn_snapshot_check_set verifies a SET snapshot: per-member anchor vs the
// live chain (naming the failing stream), algo match, and the one signature
// over the set canonical (same key-resolution rules as the single form).
fn jrn_snapshot_check_set(j &Journal, snap cx.Element) cx.Node {
	algo := jrn_snapshot_attr(snap, 'hash-algo')
	if algo != '' && algo != j.hash_algo {
		return jrn_snapshot_set_verification(false, 'algo-mismatch', '')
	}
	members := jrn_snapshot_members(snap)
	if members.len == 0 {
		return jrn_snapshot_set_verification(false, 'anchor-mismatch', '')
	}
	for m in members {
		stream := jrn_entry_attr(m, 'stream')
		at_seq := jrn_entry_attr(m, 'at-seq').int()
		anchor := jrn_entry_attr(m, 'anchor-hash')
		live := if !jrn_is_default(stream) {
			st := jrn_named_get(j, stream) or {
				return jrn_snapshot_set_verification(false, 'anchor-mismatch', stream)
			}
			jrn_state_live_hash(j, stream, st, at_seq)
		} else {
			jrn_live_hash(j, at_seq)
		}
		if live == '' || live != anchor {
			return jrn_snapshot_set_verification(false, 'anchor-mismatch', stream)
		}
	}
	sig_algo := jrn_snapshot_attr(snap, 'sig-algo')
	if sig_algo == 'none' || sig_algo == '' {
		if jrn_snapshot_attr(snap, 'signature') != '' {
			return jrn_snapshot_set_verification(false, 'unsupported-suite', '')
		}
		return jrn_snapshot_set_verification(true, 'unsigned', '')
	}
	cx.cx_suite_verify_gate(sig_algo) or {
		return jrn_snapshot_set_verification(false, 'unsupported-suite', '')
	}
	canonical := jrn_snapshot_set_canonical(members, algo)
	sig_hex := jrn_snapshot_attr(snap, 'signature')
	signer := jrn_snapshot_attr(snap, 'signer')
	pub_bytes := if signer != '' {
		did_key_bytes(signer) or {
			return jrn_snapshot_set_verification(false, 'signer-unresolvable', '')
		}
	} else {
		pub_hex := jrn_snapshot_attr(snap, 'verify-key')
		jrn_hex_to_bytes(pub_hex) or {
			return jrn_snapshot_set_verification(false, 'signature-invalid', '')
		}
	}
	if !jrn_snapshot_verify_sig(canonical, sig_hex, pub_bytes) {
		return jrn_snapshot_set_verification(false, 'signature-invalid', '')
	}
	return jrn_snapshot_set_verification(true, '', '')
}

fn jrn_snapshot_verify(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: snapshot-verify expects (journal, snapshot)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	if !args[1].is_element() {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: snapshot-verify expects a [snapshot]')
	}
	snap := args[1].element()
	if snap.name != 'snapshot' {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: not a [snapshot]')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	// S6.4 (§6.1): over a cx-store(+xsp):// handle the crypto check rides the
	// pushdown journal-snapshot-verify — ONE exchange, the anchor checked
	// against the daemon's AUTHORITATIVE chain, the finding (or refusal)
	// crossing verbatim. The appointment layer below is client-side either
	// way — the registry handle is local.
	mut finding := cx.mk_element(cx.Element{})
	mut have := false
	if ms := store_lookup(j.store_id) {
		if ms.remote != unsafe { nil } && ms.remote.xsp != unsafe { nil } {
			hex := sxj_image(cx.mk_element(snap))
			r, okx := xcl_exchange(ms.remote, 'journal-snapshot-verify', '[journal-snapshot-verify tenant="${j.tenant}" [snapshot::bytes 0x${hex}]]')
			if !okx || is_err_value(r) {
				return r
			}
			finding = r
			have = true
		}
	}
	if !have {
		if jrn_snapshot_is_set(snap) {
			finding = jrn_snapshot_check_set(j, snap)
		} else {
			at_seq := jrn_snapshot_attr(snap, 'at-seq').int()
			valid, reason := jrn_snapshot_check(j, snap)
			finding = jrn_snapshot_verification(valid, reason, at_seq)
		}
	}
	return jrn_snapshot_appointment(snap, opts, finding)
}

// jrn_map_element extracts an element child named `name` from a `{key: [name …]}`
// map entry (the jrn_map_snapshot traversal, generalized).
fn jrn_map_element(m cx.Node, key string, name string) ?cx.Element {
	if m.is_map_node() {
		v := m.map_get(key) or { return none }
		if v.is_element() && v.element().name == name {
			return *v.element()
		}
		return none
	}
	if m.is_element() {
		for it in m.element().items {
			if it.is_element() {
				if it.element().name == key && it.element().items.len > 0 {
					inner := it.element().items[0]
					if inner.is_element() && inner.element().name == name {
						return *inner.element()
					}
				}
				if it.element().name == name {
					return *it.element()
				}
			}
		}
	}
	return none
}

// jrn_snapshot_appointment applies the S6.4 opt-in appointment layer (§3.7):
// under opts.require-appointed the crypto-valid snapshot's signature-bound
// signer= DID must hold the `snapshot-sign` capability — over opts.scope when
// given — in the caller-designated [authz-store] registry (opts.authz), the
// same VC-compiled capability calculus as the profile's §6.1 rows. Failure is
// the FINDING valid=false reason=:not-appointed (the registry's [deny …] as
// its child) — never a fault; a missing/closed registry handle is the misuse
// CXER4610. Without require-appointed the crypto finding passes through
// untouched (the pre-S6.4 shape).
fn jrn_snapshot_appointment(snap cx.Element, opts cx.Node, finding cx.Node) ?cx.Node {
	if (jrn_map_get(opts, 'require-appointed') or { '' }) != 'true' {
		return finding
	}
	az := jrn_map_element(opts, 'authz', 'authz-store') or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: require-appointed needs opts.authz (an open [authz-store …] registry handle)')
	}
	s := authz_store_from_arg(cx.mk_element(az)) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: require-appointed needs opts.authz (an open [authz-store …] registry handle)')
	}
	if !finding.is_element() {
		return finding
	}
	fe := finding.element()
	if jrn_snapshot_attr(fe, 'valid') != 'true' {
		// the crypto reason dominates — an artifact that fails the pure check
		// is never additionally adjudicated.
		return finding
	}
	at_seq := jrn_snapshot_attr(fe, 'at-seq').int()
	signer := jrn_snapshot_attr(snap, 'signer')
	if signer == '' || jrn_snapshot_attr(fe, 'reason') == ':unsigned' {
		// no signature-bound signer to adjudicate — an unsigned snapshot or a
		// hint-less signed one cannot be the appointed signer's (fail closed).
		return jrn_snapshot_verification(false, 'not-appointed', at_seq)
	}
	scope := jrn_map_get(opts, 'scope') or { '' }
	mut req_items := [
		cx.mk_element(cx.Element{
			name:  'actor'
			items: [
				cx.mk_element(cx.Element{
					name:  'agent'
					attrs: [cx.Attribute{
						name:  'id'
						value: cx.sv_of(signer)
					}]
				}),
			]
		}),
		cx.mk_element(cx.Element{
			name:  'capability'
			attrs: [cx.Attribute{
				name:  'name'
				value: cx.sv_of('snapshot-sign')
			}]
		}),
	]
	if scope != '' {
		req_items << cx.mk_element(cx.Element{
			name:  'slice'
			attrs: [cx.Attribute{
				name:  'path'
				value: cx.sv_of(scope)
			}]
		})
	}
	req_items << cx.mk_element(cx.Element{
		name:  'tenant'
		attrs: [cx.Attribute{
			name:  'id'
			value: cx.sv_of(s.tenant)
		}]
	})
	dec := authz_decide(s, cx.Element{ name: 'authz-request', items: req_items },
		map[string]cx.Node{})
	if dec.is_element() && dec.element().name == 'permit' {
		return finding
	}
	return cx.mk_element(cx.Element{
		name:  'snapshot-verification'
		attrs: [
			cx.Attribute{
				name:  'valid'
				value: cx.sv_of(false)
			},
			cx.Attribute{
				name:  'at-seq'
				value: cx.sv_of(i64(at_seq))
			},
			cx.Attribute{
				name:  'reason'
				value: cx.sv_of(':not-appointed')
			},
		]
		items: [dec]
	})
}

// ── retention ──────────────────────────────────────────────────────────────

// jrn_map_get_node reads an ELEMENT-valued opts entry (jrn_map_get reads
// scalars only).
// jrn_signing_key reads opts.signing-key — the hex-encoded ed25519 seed — as a
// plain string or as a `[?secret]` holding one (journal.md §4.8;
// cx-platform-secrets#2: a runner's snapshot key resolved through the secrets
// seam, `secrets.md` §3). A secret is CONSUMED here, at the signing point, the
// way crypto uses a secret key (cxdm.md §12.3, RULED: SEC-1 Letter 34.3): the
// seed signs and is never written into the snapshot, an err or a log, so the
// read charges no `secret-reveal`.
fn jrn_signing_key(opts cx.Node) string {
	if v := jrn_map_get_node(opts, 'signing-key') {
		if inner := secret_consume(v) {
			if inner.is_scalar_node() {
				return cx.scalar_value_str_public(inner.scalar_value())
			}
			return ''
		}
	}
	return jrn_map_get(opts, 'signing-key') or { '' }
}

fn jrn_map_get_node(m cx.Node, key string) ?cx.Node {
	if v := m.map_get(key) {
		return v
	}
	if m.is_element() {
		if m.element().name == 'map' {
			for it in m.element().items {
				if it.is_element() && it.element().name == key {
					if it.element().items.len > 0 {
						return it.element().items[0]
					}
				}
			}
		}
	}
	return none
}

// jrn_declare_adapter_stream applies an open-time `declare=` opt — the
// stream-7 handle-floor slice the live-modes adapter contract mandates
// (L134: the guarantee ladder is DECLARED per adapter stream; "one
// declaration mechanism — stream 7's"). The declaration persists in the
// journal's own store behind `cx-live/adapter/<tenant>[/s/<stream>]`;
// re-declaration is idempotent, a CONFLICTING re-declaration refuses
// (the fabric §9.1 group-policy precedent). Returns the refusal, or none.
fn jrn_declare_adapter_stream(j &Journal, dnode cx.Node) ?cx.Node {
	if !dnode.is_element() {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: declare= expects an [adapter-stream stream= rung= writer=] element')
	}
	el := dnode.element()
	if el.name != 'adapter-stream' {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: declare= expects an [adapter-stream …] element (got [${el.name}])')
	}
	stream := el.attr('stream')
	rung := el.attr('rung')
	writer := el.attr('writer')
	if rung !in [':complete-ordered', ':coalesced-rescan', ':snapshot-diff'] {
		return mk_err(live_err_policy_invalid, 'E_LIVE_POLICY_INVALID: adapter-stream declaration — rung `${rung}` is not a ladder atom (:complete-ordered | :coalesced-rescan | :snapshot-diff)')
	}
	if writer == '' {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: adapter-stream declaration needs a writer= principal (adapter-is-only-client)')
	}
	if j.read_only {
		return mk_err(jrn_err_read_only, 'E_JOURNAL_READ_ONLY: adapter-stream declaration on a read-only journal')
	}
	sname := if jrn_is_default(stream) { '' } else { stream }
	key := live_adapter_decl_alias(j.tenant, sname)
	// existing declaration: idempotent match, conflicting refusal.
	if existing := jrn_read_adapter_decl(j, sname) {
		if existing.attr('rung') == rung && existing.attr('writer') == writer {
			return none
		}
		return mk_err(live_err_policy_invalid, 'E_LIVE_POLICY_INVALID: adapter-stream `${stream}` is already declared (rung=${existing.attr('rung')} writer=${existing.attr('writer')}) — a conflicting re-declaration is refused; the declaration is checked once at the handle floor')
	}
	doc := cx.Element{
		name:  'adapter-stream'
		attrs: [
			cx.Attribute{
				name:  'stream'
				value: cx.sv_of(stream)
			},
			cx.Attribute{
				name:  'rung'
				value: cx.sv_of(rung)
			},
			cx.Attribute{
				name:  'writer'
				value: cx.sv_of(writer)
			},
		]
	}
	if e := jrn_set_meta_alias(j.store_id, key, cx.mk_element(doc)) {
		return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: adapter-stream declaration write failed', e)
	}
	return none
}

// jrn_read_adapter_decl loads a stream's [adapter-stream] declaration doc
// from the journal's own store, or none.
fn jrn_read_adapter_decl(j &Journal, sname string) ?cx.Element {
	ms := store_lookup(j.store_id) or { return none }
	target := jrn_adapter_decl_target(ms, j.tenant, sname)
	if target == '' {
		return none
	}
	return jrn_adapter_decl_at(ms, target)
}

// jrn_adapter_decl_target — the address a stream's declaration alias names,
// or '' (no declaration)
fn jrn_adapter_decl_target(ms &MemStore, tenant string, sname string) string {
	return jrn_adapter_decl_target_k(ms, live_adapter_decl_alias(tenant, sname))
}

// jrn_adapter_decl_target_k — jrn_adapter_decl_target of the declaration alias `alias`
fn jrn_adapter_decl_target_k(ms &MemStore, alias string) string {
	if apphold_on() {
		// P27X step 3 (CX_2037_APPHOLD): the alias alone — its lineage head
		// (live_alias_pos's position) is not read by this caller
		return live_alias_target(ms, alias)
	}
	_, t := live_alias_pos(ms, alias)
	return t
}

// g_jrn_decl_reads — declaration docs read and decoded (tests read it,
// cx-platform-store#151: one an append before the handle's memo)
__global g_jrn_decl_reads = u64(0)

// jrn_adapter_decl_at — the [adapter-stream] doc at `target`, read and decoded
fn jrn_adapter_decl_at(ms &MemStore, target string) ?cx.Element {
	stdatomic.add_u64(&g_jrn_decl_reads, 1)
	dt := ap_sub(ms, -1, 0)
	defer {
		ap_sub(ms, 6, dt)
	}
	text := store_doc_text(ms, target) or { return none }
	root := store_decode_doc(text)
	if root.is_element() {
		if root.element().name == 'adapter-stream' {
			return *root.element()
		}
	}
	return none
}

// jrn_decl_memo_cap — the most declared streams a handle keeps a memo of
const jrn_decl_memo_cap = 256

// JrnDeclMemo — the declaration a handle's append last read for a stream: the
// address its alias named and the doc's writer (a doc at an address never
// changes, so a later append whose alias names the same address reads no doc)
struct JrnDeclMemo {
	target string
	writer string
}

// jrn_declared_writer_memo — jrn_declared_writer for an append, which holds the
// store's op-lock (every append of this handle that reaches the check holds
// it, so the memo is read and written under it). The alias is read each time
// — a declaration made or moved by another handle is seen at once; the doc
// behind it is read once per address (cx-platform-store#151: the doc's read
// and decode, every append, were ~5 % of an append's CPU).
fn jrn_declared_writer_memo(mut j Journal, stream string) ?string {
	sname := if jrn_is_default(stream) { '' } else { stream }
	ms := store_lookup(j.store_id) or { return none }
	// cx-platform-store#213 C1: the declaration's alias name kept on the open stream
	target := if c1_on() {
		jrn_adapter_decl_target_k(ms, jrn_keys(mut j, stream).dalias)
	} else {
		jrn_adapter_decl_target(ms, j.tenant, sname)
	}
	if target == '' {
		return none
	}
	if m := j.decl_memo[sname] {
		if m.target == target {
			if m.writer == '' {
				return none
			}
			return m.writer
		}
	}
	d := jrn_adapter_decl_at(ms, target) or { return none }
	w := d.attr('writer')
	if j.decl_memo.len >= jrn_decl_memo_cap {
		// bounded: a handle touching many declared streams keeps at most the
		// cap's memos (cx-private#2037's live-set rule); past it they start over
		j.decl_memo = map[string]JrnDeclMemo{}
	}
	j.decl_memo[sname] = JrnDeclMemo{
		target: target
		writer: w
	}
	if w == '' {
		return none
	}
	return w
}

// jrn_declared_writer answers a stream's declared writer principal, or none.
fn jrn_declared_writer(j &Journal, stream string) ?string {
	sname := if jrn_is_default(stream) { '' } else { stream }
	d := jrn_read_adapter_decl(j, sname) or { return none }
	w := d.attr('writer')
	if w == '' {
		return none
	}
	return w
}

// ── [$journal:subscribe] / [$journal:seq-at] (§3.3; RULED: U1.13a/U1.14a) ────
//
// NOTE: both run inside the dispatch funnel, which HOLDS j.jmu (a plain,
// non-reentrant mutex) — every read here is direct field access, never a
// nested journal_stdlib_builtin call.

// jrn_stream_view reads (head, floor) for one stream, refreshing the head
// from the durable store first (shared roots).
fn jrn_stream_view(mut j Journal, stream string) (int, int) {
	jrn_refresh_head(mut j, stream)
	if jrn_is_default(stream) {
		return j.head_seq, j.base_seq
	}
	st := jrn_named_state(mut j, stream)
	return st.head_seq, st.base_seq
}

// jrn_subscribe — the local tail-follow (§3.3): a delivery-contract
// subscription over one stream, delivering committed [entry] elements in
// seq order, strictly above opts.from (default: the current head — a live
// tail). opts.from below the retained floor refuses CXER4617; beyond the
// head refuses CXER4610. Closeable; closing the journal terminates it.
fn jrn_subscribe(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 1 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: subscribe expects (journal, opts?)')
	}
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	jid := jrn_handle_of(args[0]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: subscribe expects a [journal] handle')
	}
	opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	stream := jrn_map_get(opts, 'stream') or { '' }
	head, floor := jrn_stream_view(mut j, stream)
	mut from := head // default: the live tail
	if fv := jrn_map_get(opts, 'from') {
		from = fv.int()
	}
	if from < floor {
		return mk_err('cx-err:CXER4617', 'E_JOURNAL_RESUME_GAP: from=${from} is below the retained floor (${floor}) — the resume-below-retention refusal; re-seed from a covering snapshot or the floor')
	}
	if from > head {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: subscribe from=${from} is beyond the stream head (${head})')
	}
	j.next_sub_id++
	sid := j.next_sub_id
	j.subs[sid] = &JrnSubRecord{
		stream: stream
		pos:    from
	}
	sub := cx.Element{
		name:  'journal-sub'
		attrs: [
			bus_attr_int('handle', jid),
			bus_attr_int('id', sid),
			bus_attr('stream', stream),
			bus_attr('rung', ':complete-ordered'),
			bus_attr('sharing', 'independent'),
			bus_attr('flow', 'pull'),
			bus_attr_int('from', from),
			bus_attr('retention', 'window'),
			bus_attr('on-close', 'journal-unsubscribe'),
		]
	}
	return bus_stamp_closeable(cx.mk_element(sub), 'journal-unsubscribe', fn [jid, sid] () ! {
		mut j2 := journal_lookup(jid) or { return }
		mut rec := j2.subs[sid] or { return }
		rec.closed = true
	}, mut env)
}

// jrn_seq_at — time-addressed positions (§3.3; RULED: U1.14a): the largest
// seq in the stream whose commit ts ≤ $ts, or the ABSENCE channel when the
// stream has no entry at-or-before $ts. Time is an index into positions,
// never a cursor form. Runs under jmu — direct reads only.
fn jrn_seq_at(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: seq-at expects (journal, ts, opts?)')
	}
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	mut ts := ''
	if args[1].is_scalar_node() {
		ts = cx.scalar_value_str_public((args[1].scalar_node()).value)
	}
	if ts == '' {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: seq-at expects a datetime ts')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	stream := jrn_map_get(opts, 'stream') or { '' }
	head, floor := jrn_stream_view(mut j, stream)
	// ts is monotonic non-decreasing with seq per stream (§4.3), and the
	// synthesized/committed forms are uniform UTC-Z text — lexicographic
	// comparison is time order. Walk down from the head.
	for s := head; s > floor; s-- {
		text := if jrn_is_default(stream) {
			jrn_entry_text(j, s) or { continue }
		} else {
			st := jrn_named_state(mut j, stream)
			jrn_state_entry_text(j, stream, st, s) or { continue }
		}
		e := jrn_parse_entry(text) or { continue }
		ets := jrn_entry_attr(e, 'ts')
		if ets != '' && ets <= ts {
			return cx.mk_element(cx.Element{
				name:  'position'
				attrs: [
					bus_attr_int('seq', s),
					bus_attr('ts', ets),
				]
			})
		}
	}
	return jrn_empty() // the absence channel — no entry at-or-before $ts
}

// ── the journal-sub consumption arms (Ring2SubOps; #762) ─────────────────────

fn jrn_sub_of(sub cx.Node) ?(int, int) {
	if sub.is_element() {
		if sub.element().name == 'journal-sub' {
			return sub.element().attr('handle').int(), sub.element().attr('id').int()
		}
	}
	return none
}

// jrn_sub_receive — [?receive] over a journal-sub: committed entries
// strictly above the cursor, in seq order. max=0 answers ONE entry (or
// the absence channel when the tail is quiet — the journal's own
// empty-answer posture; a worker context blocks, cancel-aware); max>0 is
// the batch form. A closed journal or a closed subscription answers
// E_JOURNAL_CLOSED (the module's closed-and-drained terminal); a cursor
// that fell below the retained floor answers CXER4617.
fn jrn_sub_receive(sub cx.Node, max int, deadline_ms i64, mut env MatchEnv) cx.Node {
	jid, sid := jrn_sub_of(sub) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: not a [journal-sub] handle')
	}
	mut j := journal_lookup(jid) or {
		return mk_err(jrn_err_closed, 'E_JOURNAL_CLOSED: the subscription\'s journal is closed')
	}
	if !j.is_open {
		return mk_err(jrn_err_closed, 'E_JOURNAL_CLOSED: the subscription\'s journal is closed')
	}
	mut rec := j.subs[sid] or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: unknown journal subscription')
	}
	if rec.closed {
		return mk_err(jrn_err_closed, 'E_JOURNAL_CLOSED: the subscription is closed')
	}
	handle := jrn_handle_element(jid, j)
	want := if max > 0 { max } else { 1 }
	mut out := []cx.Node{}
	sw := time.new_stopwatch()
	for {
		r := journal_stdlib_builtin('journal-since', [handle, jrn_int(rec.pos),
			jrn_str(rec.stream)]) or { jrn_empty() }
		if is_err_value(r) {
			return r
		}
		if r.is_element() {
			if r.element().name == 'err' {
				return r
			}
			for it in r.element().items {
				if out.len >= want {
					break
				}
				if it.is_element() {
					if it.element().name == 'entry' {
						seq := jrn_entry_attr(it.element(), 'seq').int()
						if seq <= rec.pos {
							continue
						}
						rec.pos = seq
						out << it
					}
				}
			}
		}
		if out.len >= want {
			break
		}
		if max > 0 {
			if deadline_ms >= 0 && sw.elapsed().milliseconds() < deadline_ms {
				time.sleep(time.millisecond)
				continue
			}
			break
		}
		// unbatched, quiet tail: block in a worker; the absence channel on
		// the main-thread substrate.
		if env.current_worker == unsafe { nil } {
			break
		}
		if env.current_worker.cancelled {
			return mk_err('cx-err:CXER0260', 'operation cancelled')
		}
		time.sleep(time.millisecond)
	}
	if max > 0 {
		return cx.mk_element(cx.Element{
			name:  code.seq_marker_name
			items: out
		})
	}
	if out.len == 1 {
		return out[0]
	}
	return jrn_empty()
}

// jrn_sub_ready — the non-consuming readiness probe.
fn jrn_sub_ready(sub cx.Node, mut env MatchEnv) bool {
	_ = env
	jid, sid := jrn_sub_of(sub) or { return false }
	mut j := journal_lookup(jid) or {
		// a close released it: the E_JOURNAL_CLOSED terminal surfaces on receive
		return journal_issued(jid)
	}
	if !j.is_open {
		return true // the E_JOURNAL_CLOSED terminal surfaces on receive
	}
	rec := j.subs[sid] or { return false }
	if rec.closed {
		return false
	}
	head, _ := jrn_stream_view(mut j, rec.stream)
	return head > rec.pos
}

// jrn_registered_materialization reports a live materialization registered
// on this journal stream (stream 3's L133 retention cover extension). The
// registration lives in the journal's OWN store under the
// `cx-live/materialization/<tenant>[/s/<stream>]/<name>` alias namespace
// (the fabric-offset pattern: derived-position artifacts as store data).
fn jrn_registered_materialization(j &Journal, stream string) ?string {
	mut ms := store_lookup(j.store_id) or { return none }
	// a materialization over the stream SET (`:all`) pins every stream's
	// history (cx-platform-store#1 item 1).
	all_prefix := 'cx-live/materialization/${j.tenant}/s/${jrn_all_streams}/'
	store_lock_enter(mut ms)
	mut all_name := ''
	for pair in store_alias_prefixed(ms, all_prefix) {
		all_name = pair[0][all_prefix.len..]
		break
	}
	if ms.names_lazy_order.len > 0 {
		// cx-platform-store#115 S3: the names an encrypted open left unread
		// could not be read — a registration may be among them: covered
		// (the retention refuses; it never prunes past an unread cover)
		all_name = '(alias names unreadable)'
	}
	store_lock_exit(mut ms)
	if all_name != '' {
		return all_name
	}
	prefix := if jrn_is_default(stream) {
		'cx-live/materialization/${j.tenant}/'
	} else {
		'cx-live/materialization/${j.tenant}/s/${stream}/'
	}
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	for pair in store_alias_prefixed(ms, prefix) {
		rest := pair[0][prefix.len..]
		if jrn_is_default(stream) && rest.contains('/') {
			continue // a named-stream registration under /s/… — not this stream's
		}
		return rest
	}
	return none
}

fn jrn_retain(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: retain expects (journal, policy)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	policy := args[1]
	// Stream-scoped retention (§2.1.1): policy.stream targets a named stream; the
	// boundary, the covering snapshot, and (later) the compact all resolve on it.
	stream := jrn_map_get(policy, 'stream') or { '' }
	is_def_ret := jrn_is_default(stream)
	{
		mut jk, _, _ := jrn_get_open(args[0])
		if r := jrn_keep_refusal(mut jk, stream, 'retain') {
			return r
		}
	}
	head := if is_def_ret {
		j.head_seq
	} else {
		st := jrn_named_get(j, stream) or { &StreamState{} }
		st.head_seq
	}
	// Compute the prune boundary B from the policy.
	mut boundary := 0
	if v := jrn_map_get_int(policy, 'keep-after-seq') {
		boundary = v // prune everything <= v
	} else if v := jrn_map_get_int(policy, 'keep-N') {
		boundary = head - v
		if boundary < 0 {
			boundary = 0
		}
	} else if tsv := jrn_map_get(policy, 'keep-after-time') {
		// #712 item 2 (bitemporal L116): TS resolves to the seq boundary
		// B = the highest seq whose entry ts <= TS — well-defined by §4.3
		// per-stream ts monotonicity (the same walk seq-at rides; UTC-Z
		// text is uniform, so lexicographic comparison is time order).
		// Formerly a spec'd no-op (boundary=0 unconditionally, silently
		// keep-all). A non-datetime value is the CXER4610 policy misuse.
		if !cx.is_datetime(tsv) {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: keep-after-time `${tsv}` is not a datetime')
		}
		floor := if is_def_ret {
			j.base_seq
		} else {
			(jrn_named_get(j, stream) or { &StreamState{} }).base_seq
		}
		for s := head; s > floor; s-- {
			text := if is_def_ret {
				jrn_entry_text(j, s) or { continue }
			} else {
				st := jrn_named_get(j, stream) or { &StreamState{} }
				jrn_state_entry_text(j, stream, st, s) or { continue }
			}
			e := jrn_parse_entry(text) or { continue }
			ets := jrn_entry_attr(e, 'ts')
			if ets != '' && ets <= tsv {
				boundary = s
				break
			}
		}
	} else {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: policy needs keep-after-seq / keep-N / keep-after-time')
	}
	if boundary > head {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: prune boundary ${boundary} beyond head ${head}')
	}
	// The retention cover rule EXTENDS to registered materializations
	// (stream 3, live_modes L133 / live.md §7): a journal-source relation
	// is the stream's ENTIRE history — the fold's recompute basis
	// (maintained ≡ recompute, quartet leg 4; the derived-state posture:
	// a lost checkpoint means full replay). History under a registered
	// materialization may not be compacted away; client-anchored
	// observers get the honest CXER5073 refusal instead.
	if boundary > 0 {
		if mname := jrn_registered_materialization(j, stream) {
			return mk_err(jrn_err_retention, 'E_JOURNAL_RETENTION_UNCOVERED: a registered materialization (`${mname}`) pins this stream\'s history — the retention cover rule extends to registered materializations (live modes L133); remove the registration alias before pruning')
		}
		// Stream 9 (L177 — register-or-refuse): the cover rule extends to
		// REGISTERED REPLICAS: a boundary above a replica's synced cursor
		// would strand it below the compacted floor — refuse loud; advance
		// the registration (a later sync) or deregister before pruning.
		if rid, rseq := jrn_registered_replica_below(j, stream, boundary) {
			return mk_err(jrn_err_retention, 'E_JOURNAL_RETENTION_UNCOVERED: registered replica `${rid}` is synced to seq ${rseq} < boundary ${boundary} — the retention hold extends to registered replicas (distributed_store §5); advance its registration or deregister before pruning')
		}
	}
	// The covering snapshot must verify valid + signed and cover B (§4.9).
	snap_node := jrn_map_snapshot(policy, 'snapshot') or {
		return mk_err(jrn_err_retention, 'E_JOURNAL_RETENTION_UNCOVERED: policy needs a covering snapshot')
	}
	cover_seq := jrn_snapshot_attr(snap_node, 'at-seq').int()
	if cover_seq < boundary {
		return mk_err(jrn_err_retention, 'E_JOURNAL_RETENTION_UNCOVERED: snapshot covers seq ${cover_seq} < boundary ${boundary}')
	}
	valid, reason := jrn_snapshot_check(j, snap_node)
	if !valid {
		return mk_err(jrn_err_retention, 'E_JOURNAL_RETENTION_UNCOVERED: covering snapshot invalid (${reason})')
	}
	if reason == 'unsigned' {
		return mk_err(jrn_err_snap_unsigned, 'E_JOURNAL_SNAPSHOT_UNSIGNED: an unsigned snapshot cannot be a retention cover')
	}
	// §4.9 (stream 21, L147/#716 item 2): the cover rule reads
	// covered-under-the-CURRENT-fold. A caller declaring its current fold
	// (policy.fold-id) makes the reading binding: a cover frozen under any
	// other fold — or under none — permits pruning a prefix the current
	// fold can no longer interpret, the data-loss path this closes.
	// Re-snapshot under the current fold, then prune.
	if cur_id := jrn_map_get(policy, 'fold-id') {
		if cur_id != '' {
			cover_id := jrn_snapshot_attr(snap_node, 'fold-id')
			if cover_id != cur_id {
				named := if cover_id == '' { 'no fold identity' } else { 'fold ${cover_id}' }
				return mk_err(jrn_err_retention, 'E_JOURNAL_RETENTION_UNCOVERED: the cover carries ${named} but the current fold is ${cur_id} — covered-under-the-current-fold: re-derive the cover with [\$journal:resnapshot] (§3.7) before pruning')
			}
		}
	}
	mut rattrs := [
		cx.Attribute{
			name:  'boundary'
			value: cx.sv_of(i64(boundary))
		},
		cx.Attribute{
			name:  'covered-by-seq'
			value: cx.sv_of(i64(cover_seq))
		},
	]
	if !is_def_ret {
		rattrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	return cx.mk_element(cx.Element{
		name:  'retention'
		attrs: rattrs
	})
}

// jrn_map_snapshot extracts a `[snapshot …]` from a `{snapshot: [snapshot …]}`
// map entry, or a directly-embedded [snapshot] child.
fn jrn_map_snapshot(m cx.Node, key string) ?cx.Element {
	if m.is_map_node() {
		for e in m.map_entries() {
			if e.is_decl() || e.key_str() != key {
				continue
			}
			if e.value.is_element() && e.value.element().name == 'snapshot' {
				return *e.value.element()
			}
		}
		return none
	}
	if m.is_element() {
		for it in m.element().items {
			if it.is_element() {
				if it.element().name == key && it.element().items.len > 0 {
					inner := it.element().items[0]
					if inner.is_element() && inner.element().name == 'snapshot' {
						return *inner.element()
					}
				}
				if it.element().name == 'snapshot' {
					return *it.element()
				}
			}
		}
	}
	return none
}

// ── compact (copy-forward, source intact — §4.10) ──────────────────────────

// ── rotation (#640 — segmentation + eviction as ONE composed operation) ────
//
// `journal-rotate (journal, opts)` seals the live chain at a retention
// boundary and moves the HOT WINDOW to a fresh store, composing the three
// §4.9/§4.10 primitives (snapshot → retain → compact) with a persisted
// SEGMENT INDEX so history stays discoverable:
//
//   opts: {keep-after-seq: N | keep-n: N, stream?: S, target: <new store url>,
//          signing-key: <ed25519 seed hex> | snapshot: [snapshot …]}
//
//   1. the covering snapshot: a caller-supplied signed [snapshot], or a
//      minimal ROTATION COVER built here (state = [rotation-cover], signed
//      with opts.signing-key — the fabric daemon signs with its identity
//      seed). The §4.9 contract is unchanged: no signature, no retention.
//   2. retain validates the boundary against the cover (§4.9);
//   3. compact copies the retained tail (B+1..head) into `target`, seam-
//      anchored at B (§4.10) — the target becomes the NEW HOT journal;
//   4. the segment index (`cx-journal/segments/<tenant>` in the TARGET
//      store) records the sealed predecessor (range, anchor, redacted
//      store URL) APPENDED to the predecessors it already carried — a
//      chain of rotations stays walkable from the newest hot store alone.
//
// The SOURCE journal/store are never mutated: rotation is copy-then-swap,
// so a crash mid-rotate leaves the live chain intact (retry with a fresh
// target). EVICTION is the swap itself — the caller (the fabric mount, an
// embedded deployment) repoints at the returned journal and closes the old
// handle; per-op cost then tracks the hot window, not lifetime volume.
// Credentials never enter the index: the recorded segment URL is
// userinfo-redacted (rehydration supplies its own grant at mount time).
//
// STREAMS: `stream: S` rotates one chain; `streams: 'all'` rotates the whole
// tenant journal — the default chain plus every named stream, each sealed at
// its OWN boundary (head_s − keep-n, floored at 0) — which is what a fabric
// mount swap requires: any stream not copied into the target would vanish
// from the hot window. A stream whose boundary floors at 0 is copied whole
// (nothing sealed, no index entry). `keep-after-seq` and a caller-supplied
// `snapshot` are single-stream-mode options.
fn jrn_rotate(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: rotate expects (journal, opts)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	opts := args[1]
	target := jrn_map_get(opts, 'target') or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: rotate needs opts.target (the new hot store URL)')
	}
	all_mode := (jrn_map_get(opts, 'streams') or { '' }) == 'all'
	keep_after := jrn_map_get_int(opts, 'keep-after-seq') or { -1 }
	keep_n := jrn_map_get_int(opts, 'keep-n') or { -1 }
	if keep_after < 0 && keep_n < 0 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: rotate needs keep-after-seq or keep-n')
	}
	if all_mode && keep_n < 0 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: streams=all rotation takes keep-n (per-stream boundaries)')
	}
	key_hex := jrn_signing_key(opts)
	mut supplied_snap := cx.mk_element(cx.Element{})
	mut have_snap := false
	if sn := jrn_map_snapshot(opts, 'snapshot') {
		supplied_snap = cx.mk_element(sn)
		have_snap = true
	}
	if !have_snap && key_hex == '' {
		return mk_err(jrn_err_snap_unsigned, 'E_JOURNAL_SNAPSHOT_UNSIGNED: rotate needs opts.snapshot (signed) or opts.signing-key')
	}
	if all_mode && have_snap {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: streams=all builds its own per-stream covers — pass signing-key, not snapshot')
	}
	// the streams to move: one, or the whole tenant journal.
	mut streams := []string{}
	if all_mode {
		if j.head_seq > 0 {
			streams << jrn_default_stream
		}
		// every named stream, by name — the one order `streams` answers
		// (https://github.com/cx-home/cx-platform-store/issues/147). The map's
		// own order is by name up to a lazy handle's first walk and insertion
		// order after it, and the segment index rows below follow this walk, so
		// one journal rotated to two index documents
		// (https://github.com/cx-home/cx-platform-store/issues/148). The set
		// that moves is unchanged: a named stream with no entries still moves.
		jrn_named_all(j)
		mut rot_names := j.named.keys()
		rot_names.sort()
		for name in rot_names {
			streams << name
		}
		if streams.len == 0 {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: rotate found no streams to move')
		}
	} else {
		streams << (jrn_map_get(opts, 'stream') or { '' })
	}
	// open the target ONCE — every stream compacts into the same instance
	// (repeated opens would fragment non-shared substrates like mem://).
	if target == jrn_store_url(j.store_id) {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate target collides with the live source chain')
	}
	// The target is a DERIVED open: it inherits the source's at-rest posture
	// (#785) and the source's hash-algo. A default-algo target would be
	// stamped `sha2-256` while carrying entries hashed under the source's
	// algo — a segment that fails its own `verify`.
	mut rot_opts := cx.Element{
		name:  'map'
		attrs: jrn_at_rest_attrs(j.store_id, target, opts)
	}
	rot_opts.attrs << cx.Attribute{
		name:  'hash-algo'
		value: cx.sv_of(j.hash_algo)
	}
	seg_res := jrn_open([jrn_str(target), jrn_str(j.tenant), cx.mk_element(rot_opts)]) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate target')
	}
	if is_err_value(seg_res) {
		return seg_res
	}
	seg_hid := jrn_handle_of(seg_res) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate target handle')
	}
	mut seg_jm := journal_lookup(seg_hid) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate segment lost')
	}
	mut sealed := []cx.Node{}
	mut moved := 0
	mut seg := cx.mk_element(cx.Element{})
	mut sealed_any := false
	for stream in streams {
		is_def_rot := jrn_is_default(stream)
		head := if is_def_rot {
			j.head_seq
		} else {
			st := jrn_named_get(j, stream) or { &StreamState{} }
			st.head_seq
		}
		mut boundary := 0
		if keep_after >= 0 {
			boundary = keep_after
		} else {
			boundary = head - keep_n
			if boundary < 0 {
				boundary = 0
			}
		}
		if boundary > head {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: rotate boundary ${boundary} beyond head ${head} (stream ${stream})')
		}
		if !all_mode && boundary <= 0 {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: rotate boundary ${boundary} seals nothing')
		}
		anchor := if boundary >= 1 {
			if is_def_rot {
				jrn_live_hash(j, boundary)
			} else {
				st := jrn_named_get(j, stream) or { &StreamState{} }
				jrn_state_live_hash(j, stream, st, boundary)
			}
		} else {
			jrn_genesis_prev
		}
		// boundary 0 (all-mode) seals NOTHING for this stream: it is copied
		// whole into the target, which needs no retention cover — synthesize
		// the boundary-0 descriptor for compact directly. A sealing boundary
		// (>0) takes the full §4.9 path: signed cover → retain validation.
		mut retention := cx.mk_element(cx.Element{})
		if boundary == 0 {
			mut zattrs := [
				cx.Attribute{
					name:  'boundary'
					value: cx.sv_of(i64(0))
				},
			]
			if !is_def_rot {
				zattrs << cx.Attribute{
					name:  'stream'
					value: cx.sv_of(stream)
				}
			}
			retention = cx.mk_element(cx.Element{
				name:  'retention'
				attrs: zattrs
			})
		} else {
			// the covering snapshot: supplied (single mode) or the signed rotation cover.
			mut snap := supplied_snap
			if !have_snap {
				seed := jrn_hex_to_bytes(key_hex) or {
					return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: signing-key must be hex')
				}
				cover_state := cx.mk_element(cx.Element{
					name: 'rotation-cover'
				})
				canonical := jrn_snapshot_canonical(cover_state, boundary, stream, anchor,
					j.hash_algo, '')
				sig_hex := jrn_sign(canonical, seed) or {
					return mk_err(jrn_err_snap_sig, 'E_JOURNAL_SNAPSHOT_SIG_INVALID: rotation-cover signing failed (stream ${stream})')
				}
				pub_hex := jrn_derive_pub(seed) or { '' }
				sb := jrn_build_snapshot(j.tenant, boundary, stream, anchor, j.hash_algo, '',
					true, sig_hex, pub_hex, '', cover_state)
				if sb.is_element() {
					snap = cx.mk_element(*sb.element())
				}
			}
			// retain (§4.9 validation) for THIS stream.
			mut retain_items := [
				sw_kv('keep-after-seq', bus_int(boundary)),
				sw_kv('snapshot', snap),
			]
			if !is_def_rot {
				retain_items << sw_kv('stream', bus_str(stream))
			}
			retention = jrn_retain([args[0], cx.mk_map(retain_items)]) or {
				return mk_err(jrn_err_retention, 'E_JOURNAL_RETENTION_UNCOVERED: rotate retain failed (stream ${stream})')
			}
			if is_err_value(retention) {
				return retention
			}
		}
		mut ret_el := cx.Element{}
		if retention.is_element() {
			ret_el = *retention.element()
		}
		sr := jrn_compact_into(j, mut seg_jm, seg_hid, ret_el) or {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate compact failed (stream ${stream})')
		}
		if is_err_value(sr) {
			return sr
		}
		seg = sr
		moved++
		if boundary > 0 {
			mut sealed_attrs := [
				cx.Attribute{
					name:  'to'
					value: cx.sv_of(i64(boundary))
				},
				cx.Attribute{
					name:  'anchor'
					value: cx.sv_of(anchor)
				},
				cx.Attribute{
					name:  'store'
					value: cx.sv_of(store_url_redact_userinfo(jrn_store_url(j.store_id)))
				},
			]
			if !is_def_rot {
				sealed_attrs << cx.Attribute{
					name:  'stream'
					value: cx.sv_of(stream)
				}
			}
			sealed << cx.mk_element(cx.Element{
				name:  'segment'
				attrs: sealed_attrs
			})
			sealed_any = true
		}
	}
	seg_id := jrn_handle_of(seg) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate segment handle lost')
	}
	seg_j := journal_lookup(seg_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate segment journal lost')
	}
	// the segment index in the NEW store: sealed entries appended to the
	// predecessors the OLD store already recorded — the rotation chain stays
	// walkable from the newest hot store alone.
	mut seg_items := jrn_read_segment_index(j.store_id, j.tenant)
	prior := seg_items.len
	for s in sealed {
		seg_items << s
	}
	if sealed_any || prior > 0 {
		if e := jrn_set_meta_alias(seg_j.store_id, jrn_segments_alias(j.tenant), cx.mk_element(cx.Element{
			name:  'journal-segments'
			items: seg_items
		}))
		{
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate segment-index write failed',
				e)
		}
	}
	// opts.carry — alias-name prefixes whose entries (doc + pointer) ride into
	// the new hot store: the consumer plane's durable state (fabric group
	// offsets / policies / delivery records) lives beside the chain, and a
	// rotation that left it behind would silently reset every consumer group.
	if carry := jrn_map_get_seq(opts, 'carry') {
		lst := store_stdlib_builtin('store-list-aliases', [jrn_store_handle(j.store_id)]) or {
			jrn_null()
		}
		if lst.is_element() {
			for it in lst.element().items {
				if it.is_element() && it.element().name == 'alias' {
					aname := it.element().attr('name')
					mut matched_prefix := false
					for p in carry {
						if p != '' && aname.starts_with(p) {
							matched_prefix = true
							break
						}
					}
					if !matched_prefix {
						continue
					}
					ahash := it.element().attr('hash')
					text := jrn_store_get_doc_text(j.store_id, ahash) or { continue }
					doc := cx.parse(text) or { continue }
					if doc.elements.len == 0 {
						continue
					}
					nh, cerr := jrn_store_put_doc_err(seg_j.store_id, doc.elements[0])
					if nh == '' {
						if ce := cerr {
							return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate carry failed for alias ${aname}',
								ce)
						}
						return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate carry failed for alias ${aname}')
					}
					if ce := jrn_store_set_alias(seg_j.store_id, aname, nh) {
						return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: rotate carry pointer failed for ${aname}',
							ce)
					}
				}
			}
		}
	}
	return cx.mk_element(cx.Element{
		name:  'rotated'
		attrs: [
			cx.Attribute{
				name:  'streams'
				value: cx.sv_of(i64(moved))
			},
			cx.Attribute{
				name:  'sealed'
				value: cx.sv_of(i64(sealed.len))
			},
			cx.Attribute{
				name:  'segments'
				value: cx.sv_of(i64(seg_items.len))
			},
			cx.Attribute{
				name:  'target'
				value: cx.sv_of(store_url_redact_userinfo(target))
			},
		]
		items: [seg]
	})
}

// jrn_segments_alias names the per-tenant segment index (the sealed-history
// chain walkable from the newest hot store).
fn jrn_segments_alias(tenant string) string {
	return 'cx-journal/segments/${tenant}'
}

// jrn_read_segment_index returns the store's recorded sealed segments
// ([] when none — a first rotation).
fn jrn_read_segment_index(store_id int, tenant string) []cx.Node {
	e := jrn_get_meta_doc(store_id, jrn_segments_alias(tenant)) or { return []cx.Node{} }
	if e.name != 'journal-segments' {
		return []cx.Node{}
	}
	mut out := []cx.Node{}
	for it in e.items {
		if it.is_element() && it.element().name == 'segment' {
			out << it
		}
	}
	return out
}

fn jrn_compact(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: compact expects (journal, opts)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	opts := args[1]
	{
		mut jk, _, _ := jrn_get_open(args[0])
		if r := jrn_keep_refusal(mut jk, jrn_map_get(opts, 'stream') or { '' }, 'compact') {
			return r
		}
	}
	retention := jrn_map_retention(opts) or {
		return mk_err(jrn_err_retention, 'E_JOURNAL_RETENTION_UNCOVERED: compact needs an opts.retention from retain')
	}
	target := jrn_map_get(opts, 'target') or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: compact needs opts.target store URL')
	}
	// Collision guard: a target that names the SAME live store URL as the
	// source → CXER4600 (never compact onto a live chain).
	src_url := jrn_store_url(j.store_id)
	if target == src_url {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: compact target collides with the live source chain')
	}
	// Open the new segment store + journal (a fresh tenant chain). Stream 7
	// (L123): a compact target is itself an open — the caller's
	// `consistency` key rides through as the segment handle's floor
	// (journal.md §4.4).
	// The segment is a DERIVED open: the source's at-rest posture (#785) and
	// hash-algo carry, so the copy-forward lands sealed-as-the-source and the
	// segment's stamped algo matches the hashes its entries were written with.
	mut seg_opts := cx.Element{
		name:  'map'
		attrs: jrn_at_rest_attrs(j.store_id, target, opts)
	}
	seg_opts.attrs << cx.Attribute{
		name:  'hash-algo'
		value: cx.sv_of(j.hash_algo)
	}
	if cnode := jrn_map_get_node(opts, 'consistency') {
		seg_opts.items << cx.mk_element(cx.Element{
			name:  'consistency'
			items: [cnode]
		})
	}
	seg_res := jrn_open([jrn_str(target), jrn_str(j.tenant), cx.mk_element(seg_opts)]) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: compact target')
	}
	if is_err_value(seg_res) {
		return seg_res
	}
	seg_id := jrn_handle_of(seg_res) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: compact target handle')
	}
	mut seg := journal_lookup(seg_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: compact segment lost')
	}
	return jrn_compact_into(j, mut seg, seg_id, retention)
}

// jrn_compact_into copies one stream's retained tail into an ALREADY-OPEN
// segment journal (#640: a multi-stream rotation opens the target ONCE and
// compacts every stream into the same instance — repeated jrn_open would
// land each stream in a fresh store for non-shared substrates like mem://).
// jrn_copy_payload_doc carries an entry's DETACHED payload doc into the
// segment store (I1 row 11, #720/L184): rotation copies entry docs
// verbatim, and the payload doc must travel too or the rotated chain
// would read event-less. An already-shredded payload copies nothing —
// the shred SURVIVES rotation, by design. Address stability holds by
// construction (put-doc recomputes the same canonical-text address).
fn jrn_copy_payload_doc(src_store int, dst_store int, e cx.Element) {
	addr := jrn_entry_attr(e, 'payload')
	if addr == '' {
		return
	}
	text := jrun_payload_text_of(src_store, &e, addr) or { return }
	doc := cx.parse(text) or { return }
	if doc.elements.len == 0 {
		return
	}
	_ := jrn_store_put_doc(dst_store, doc.elements[0]) or { return }
}

fn jrn_compact_into(j &Journal, mut seg Journal, seg_id int, retention cx.Element) ?cx.Node {
	boundary := jrn_retention_attr(retention, 'boundary').int()
	// #1246: the copy-forward streams entry-by-entry through the store instead
	// of accumulating every copied text in the segment handle. The only state
	// the loop owes its caller is how many landed and what the last one was.
	mut copied := 0
	mut last_seq := 0
	mut last_hash := ''
	// Per-stream compact (§2.1.1): if the retention is stream-scoped, copy that
	// named stream's retained tail into the segment's SAME named stream, with the
	// seam on the named chain. The default chain is left untouched in the segment.
	cstream := jrn_retention_attr(retention, 'stream')
	if !jrn_is_default(cstream) {
		src_st := jrn_named_get(j, cstream) or {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: compact unknown stream "${cstream}"')
		}
		mut seg_st := jrn_named_state(mut seg, cstream)
		seg_st.base_seq = boundary
		seg_st.seam_anchor = jrn_state_live_hash(j, cstream, src_st, boundary)
		for s in boundary + 1 .. src_st.head_seq + 1 {
			text := jrn_state_entry_text(j, cstream, src_st, s) or { break }
			e := jrn_parse_entry(text) or { break }
			jrn_copy_payload_doc(j.store_id, seg.store_id, e)
			dhash := jrn_store_put_doc(seg.store_id, cx.mk_element(e)) or { break }
			if perr := jrn_store_set_alias(seg.store_id, jrn_entry_alias_s(seg.tenant, cstream,
				s), dhash)
			{
				return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: compact entry pointer write failed at seq ${s}',
					perr)
			}
			// #1246: the copy is a stream, not an accumulation — the segment's
			// head is the LAST entry copied, so only that one is carried forward.
			copied++
			last_seq = jrn_entry_attr(e, 'seq').int()
			last_hash = jrn_entry_attr(e, 'hash')
		}
		if copied > 0 {
			seg_st.head_seq = last_seq
			seg_st.head_hash = last_hash
			if perr := jrn_set_meta_alias(seg.store_id, jrn_head_alias_s(seg.tenant, cstream),
				jrn_head_doc(seg_st.head_seq, seg_st.head_hash))
			{
				return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: compact head write failed',
					perr)
			}
			if perr := jrn_index_stream(seg.store_id, seg.tenant, cstream) {
				return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: compact stream index write failed',
					perr)
			}
		} else {
			seg_st.head_seq = boundary
			seg_st.head_hash = seg_st.seam_anchor
		}
		return jrn_handle_element(seg_id, seg)
	}
	// The segment starts at the retention boundary: its first retained entry is
	// seq=boundary+1 (the seam), anchored against entry boundary's hash — which
	// equals the covering snapshot's anchor-hash (§4.10).
	seg.base_seq = boundary
	seg.seam_anchor = jrn_live_hash(j, boundary)
	// Copy the retained tail (boundary+1 .. head) verbatim into the new segment
	// (bytes unchanged — same seq/prev-hash/hash; §4.10). The source is read
	// only; never edited.
	for s in boundary + 1 .. j.head_seq + 1 {
		text := jrn_entry_text(j, s) or { break }
		e := jrn_parse_entry(text) or { break }
		jrn_copy_payload_doc(j.store_id, seg.store_id, e)
		dhash := jrn_store_put_doc(seg.store_id, cx.mk_element(e)) or { break }
		if perr := jrn_store_set_alias(seg.store_id, jrn_entry_alias(seg.tenant, s), dhash) {
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: compact entry pointer write failed at seq ${s}',
				perr)
		}
		// #1246: see above — the head is the last entry copied.
		copied++
		last_seq = jrn_entry_attr(e, 'seq').int()
		last_hash = jrn_entry_attr(e, 'hash')
	}
	if copied > 0 {
		seg.head_seq = last_seq
		seg.head_hash = last_hash
		if perr := jrn_set_meta_alias(seg.store_id, jrn_head_alias(seg.tenant), jrn_head_doc(seg.head_seq,
			seg.head_hash))
		{
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: compact head write failed',
				perr)
		}
	} else {
		seg.head_seq = boundary
		seg.head_hash = seg.seam_anchor
	}
	return jrn_handle_element(seg_id, seg)
}

fn jrn_map_retention(m cx.Node) ?cx.Element {
	// RULED: RP-3 (#1206) — the opts MAP arm. The element walk below reads
	// the `[opts [retention …]]` element spelling and is unchanged.
	if m.is_map_node() {
		v := m.map_get('retention') or { return none }
		if v.is_element() && v.element().name == 'retention' {
			return *v.element()
		}
		return none
	}
	if m.is_element() {
		for it in m.element().items {
			if it.is_element() {
				if it.element().name == 'retention' && it.element().items.len > 0 {
					inner := it.element().items[0]
					if inner.is_element() && inner.element().name == 'retention' {
						return *inner.element()
					}
				}
				if it.element().name == 'retention' {
					return *it.element()
				}
			}
		}
	}
	return none
}

fn jrn_retention_attr(r cx.Element, name string) string {
	for a in r.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return ''
}

fn jrn_store_url(store_id int) string {
	ms := store_lookup(store_id) or { return '' }
	return ms.url
}

// ── env-aware dispatch ($fn verbs: fold/replay/dry-run/snapshot/fold-from) ──
//
// Reached from dispatch_call_l in eval.v BEFORE the env-free chain. Returns
// none for every non-journal-env name so the caller falls through.

// journal_stdlib_builtin_env carries the callable-applying verbs. Same
// per-journal serialization as journal_stdlib_builtin (#642); the fold
// callbacks are purity-enforced (CXER4611), so they can never re-enter a
// journal op and the plain mutex cannot self-deadlock.
fn journal_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	// every call name reaches this hook (code.dispatch_call_fallback): only a journal verb reads
	// its first argument (cx-platform-store#30)
	if !name.starts_with('journal-') || !jrn_env_verb(name) {
		return none
	}
	mut jl := &JrnGate(unsafe { nil })
	if args.len > 0 {
		if id := jrn_handle_of(args[0]) {
			if mut j := journal_lookup(id) {
				jl = j.jmu
				jl.@lock()
				stdatomic.add_u64(&g_jrn_jmu_takes, 1)
				jrn_pend_sweep(mut j)
			}
		}
	}
	r := journal_stdlib_builtin_env_op(name, args, mut env) or {
		if jl != unsafe { nil } {
			jl.unlock()
		}
		return none
	}
	if jl != unsafe { nil } {
		jl.unlock()
	}
	return r
}

fn journal_stdlib_builtin_env_op(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	match name {
		'journal-subscribe' {
			return jrn_subscribe(args, mut env)
		}
		'journal-fold' {
			return jrn_fold(args, mut env)
		}
		'journal-txn' {
			return jrn_txn(args, mut env)
		}
		'journal-fold-slice' {
			return jrn_fold_slice(args, mut env)
		}
		'journal-fold-value' {
			return jrn_fold_value(args, mut env)
		}
		'journal-replay' {
			return jrn_replay(args, mut env)
		}
		'journal-dry-run' {
			return jrn_dry_run(args, mut env)
		}
		'journal-snapshot' {
			return jrn_snapshot(args, mut env)
		}
		'journal-resnapshot' {
			// §3.7 (RULED: SEA-1): re-derive a checkpoint under the CURRENT
			// fold quadruple — the L147 maintenance discipline as a verb.
			return jrn_resnapshot(args, mut env)
		}
		'journal-fold-from' {
			return jrn_fold_from(args, mut env)
		}
		'journal-coherence' {
			// stream 21 (L151): the coverage pre-flight applies the caller's
			// upcast chain, so coherence lives on the env chain.
			return jrn_coherence(args, mut env)
		}
		'journal-upcast' {
			return jrn_upcast(args, mut env)
		}
		'journal-apply-erasures' {
			// stream 9 (the stream-20 joint requirement): each application
			// is the replica's OWN erase-subject — same env-chain reach.
			return jrn_apply_erasures(args, mut env)
		}
		'journal-replicate' {
			// #784 S1 (distributed_store.md §5.1): one replica round —
			// ingest-stream per origin stream, then apply-erasures
			return jrn_replicate(args, mut env)
		}
		'journal-erase-subject' {
			// stream 20: the recorded command reaches the in-process dedup
			// registry (stream-6 records) through the env chain.
			return jrn_erase_subject(args, mut env)
		}
		else {
			return none
		}
	}
}

// jrn_assert_pure checks a $fn value is pure (§2.7 determinism guard). A
// closure-sentinel whose body calls any impure builtin → CXER4611. A builtin
// fn value is pure iff the builtin itself is not impure-classified.
fn jrn_assert_pure(fv cx.Node, mut env MatchEnv) ?cx.Node {
	cl := resolve_closure(fv, env) or {
		return mk_err(jrn_err_fold_impure, 'E_JOURNAL_FOLD_IMPURE: fold expects a callable $fn')
	}
	if cl.builtin_name != '' {
		if builtin_is_impure(cl.builtin_name) {
			return mk_err(jrn_err_fold_impure, 'E_JOURNAL_FOLD_IMPURE: $fn `${cl.builtin_name}` is impure')
		}
		return none
	}
	if cl.body().len > 0 {
		if node_calls_impure_builtin(cl.body_node()) {
			return mk_err(jrn_err_fold_impure, 'E_JOURNAL_FOLD_IMPURE: $fn calls an impure operation; fold must be deterministic')
		}
	}
	return none
}

// jrn_fold_upcast_default folds the default chain 1..to under an optional
// §3.9 chain (fn or derived form) — the snapshot/resnapshot fold body
// (RULED: SEA-1). Without a chain it is jrn_fold_entries byte-identically.
fn jrn_fold_upcast_default(j &Journal, to int, init cx.Node, fv cx.Node, has_up bool, chain cx.Node, mut env MatchEnv) cx.Node {
	if !has_up {
		return jrn_fold_entries(j, 1, to, init, fv, mut env)
	}
	items := jrn_collect_range(j, 1, to)
	uitems, uerr, uok := jrn_upcast_stage(items, true, chain, mut env)
	if !uok {
		return uerr
	}
	mut acc := init
	for entry in uitems {
		acc = apply_fn_value(fv, [acc, entry], mut env) or { return err_to_node(err) }
	}
	return acc
}

// jrn_fold_upcast_stream is the named-stream twin of jrn_fold_upcast_default.
fn jrn_fold_upcast_stream(j &Journal, stream string, st &StreamState, to int, init cx.Node, fv cx.Node, has_up bool, chain cx.Node, mut env MatchEnv) cx.Node {
	if !has_up {
		return jrn_fold_state_entries(j, stream, st, 1, to, init, fv, mut env)
	}
	items := jrn_state_collect_range_of(j, stream, st, 1, to)
	uitems, uerr, uok := jrn_upcast_stage(items, true, chain, mut env)
	if !uok {
		return uerr
	}
	mut acc := init
	for entry in uitems {
		acc = apply_fn_value(fv, [acc, entry], mut env) or { return err_to_node(err) }
	}
	return acc
}

// jrn_fold_entries folds [from..to] with the pure $fn over init. The pure
// check is enforced by the caller; here we just apply.
// jrn_fold_entries always yields a node: the final state, or an err-node VALUE
// if the reducer raised (errors-are-values, §4 / code.md §9.1.2). It never
// returns `none`.
fn jrn_fold_entries(j &Journal, from int, to int, init cx.Node, fv cx.Node, mut env MatchEnv) cx.Node {
	mut acc := init
	items := jrn_collect_range(j, from, to)
	for entry in items {
		acc = apply_fn_value(fv, [acc, entry], mut env) or { return err_to_node(err) }
	}
	return acc
}

// jrn_fold_state_entries folds a NAMED stream's range (§2.1.1). Tenant-wide state
// is the caller's order-independent composition of per-stream folds — the journal
// exposes per-stream fold + `streams`, but cannot merge opaque user states itself.
fn jrn_fold_state_entries(j &Journal, stream string, st &StreamState, from int, to int, init cx.Node, fv cx.Node, mut env MatchEnv) cx.Node {
	mut acc := init
	// I1 row 11: folds see the HYDRATED entry (event re-attached).
	for entry in jrn_state_collect_range_of(j, stream, st, from, to) {
		acc = apply_fn_value(fv, [acc, entry], mut env) or { return err_to_node(err) }
	}
	return acc
}

fn jrn_fold(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: fold expects (journal, fn, init)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	fv := args[1]
	init := args[2]
	if e := jrn_assert_pure(fv, mut env) {
		return e
	}
	stream := jrn_opt_stream(args, 3)
	// §3.8 (stream 8, L118): trailing opts carry the bitemporal axes —
	// at-seq (the TX pin; the stream-7 L125 always-on guard rides it exactly
	// as on replay) and valid-at (engages the pre-fold projection). Without
	// either, the shipped fold path runs byte-identically.
	opts := if args.len > 4 { args[4] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	mut pinned := false
	mut at := 0
	if v := jrn_map_get_int(opts, 'at-seq') {
		pinned = true
		at = v
	}
	has_vt, vt_ns, verr, vok := jrn_opt_valid_at(opts)
	if !vok {
		return verr
	}
	// §3.9 (stream 21, L146): a given upcast chain engages the seam — the
	// SAME pure pre-fold stage as §3.8, composed upcast-THEN-projection.
	mut has_up := false
	mut chain := jrn_null()
	if c := jrn_map_get_node(opts, 'upcast') {
		if e := jrn_chain_check(c, mut env) {
			return e
		}
		has_up = true
		chain = c
	}
	if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return init } // empty/unknown stream → fold of nothing = init
		if !pinned && !has_vt && !has_up {
			return jrn_fold_state_entries(j, stream, st, 1, st.head_seq, init, fv, mut env)
		}
		mut to := st.head_seq
		if pinned {
			if at > st.head_seq || at < 1 {
				return mk_err(jrn_err_seq_out_range, 'E_JOURNAL_SEQ_OUT_OF_RANGE: fold at-seq ${at} beyond stream head ${st.head_seq}')
			}
			if st.base_seq > 0 {
				return cst_pin_refusal('journal:fold', 'at-seq-pinned', at, st.base_seq,
					'fold-from over the covering snapshot reconstructs the pinned state')
			}
			to = at
		}
		items := jrn_state_collect_range_of(j, stream, st, 1, to)
		uitems, uerr, uok := jrn_upcast_stage(items, has_up, chain, mut env)
		if !uok {
			return uerr
		}
		out, perr, pok := jrn_temporal_project(uitems, false, 0, has_vt, vt_ns)
		if !pok {
			return perr
		}
		mut acc := init
		for entry in out {
			acc = apply_fn_value(fv, [acc, entry], mut env) or { return err_to_node(err) }
		}
		return acc
	}
	if !pinned && !has_vt && !has_up {
		return jrn_fold_entries(j, 1, j.head_seq, init, fv, mut env)
	}
	mut to := j.head_seq
	if pinned {
		if at > j.head_seq || at < 1 {
			return mk_err(jrn_err_seq_out_range, 'E_JOURNAL_SEQ_OUT_OF_RANGE: fold at-seq ${at} beyond head ${j.head_seq}')
		}
		if j.base_seq > 0 {
			return cst_pin_refusal('journal:fold', 'at-seq-pinned', at, j.base_seq,
				'fold-from over the covering snapshot reconstructs the pinned state')
		}
		to = at
	}
	items := jrn_collect_range(j, 1, to)
	uitems, uerr, uok := jrn_upcast_stage(items, has_up, chain, mut env)
	if !uok {
		return uerr
	}
	out, perr, pok := jrn_temporal_project(uitems, false, 0, has_vt, vt_ns)
	if !pok {
		return perr
	}
	mut acc := init
	for entry in out {
		acc = apply_fn_value(fv, [acc, entry], mut env) or { return err_to_node(err) }
	}
	return acc
}

fn jrn_fold_slice(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 5 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: fold-slice expects (journal, fn, init, from, to)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	fv := args[1]
	init := args[2]
	from := jrn_arg_int(args[3]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: fold-slice from')
	}
	to := jrn_arg_int(args[4]) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: fold-slice to')
	}
	if from > to {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: from > to')
	}
	if e := jrn_assert_pure(fv, mut env) {
		return e
	}
	stream := jrn_opt_stream(args, 5)
	if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return init }
		return jrn_fold_state_entries(j, stream, st, from, to, init, fv, mut env)
	}
	return jrn_fold_entries(j, from, to, init, fv, mut env)
}

// jrn_fold_value folds an already-materialized [sequence element] of entries —
// the PURE core; no backend access (§3.4/§4.6).
fn jrn_fold_value(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: fold-value expects (entries, fn, init)')
	}
	entries := args[0]
	fv := args[1]
	mut acc := args[2]
	if e := jrn_assert_pure(fv, mut env) {
		return e
	}
	items := iterate(entries)
	for entry in items {
		acc = apply_fn_value(fv, [acc, entry], mut env) or { return err_to_node(err) }
	}
	return acc
}

fn jrn_replay(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: replay expects (journal, fn, init)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	fv := args[1]
	init := args[2]
	opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	if e := jrn_assert_pure(fv, mut env) {
		return e
	}
	// §3.9 (stream 21, L146): the upcast chain — TODAY'S chain, even under an
	// at-seq pin (a past-state read is a function of (entries, chain, fn,
	// init), never of a date).
	mut has_up := false
	mut chain := jrn_null()
	if c := jrn_map_get_node(opts, 'upcast') {
		if e := jrn_chain_check(c, mut env) {
			return e
		}
		has_up = true
		chain = c
	}
	stream := jrn_map_get(opts, 'stream') or { '' }
	if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return init }
		mut sfrom := jrn_map_get_int(opts, 'from') or { 1 }
		mut sto := jrn_map_get_int(opts, 'to') or { st.head_seq }
		mut spinned := false
		if at := jrn_map_get_int(opts, 'at-seq') {
			sfrom = 1
			sto = at
			spinned = true
		}
		if sto > st.head_seq || sfrom < 1 {
			return mk_err(jrn_err_seq_out_range, 'E_JOURNAL_SEQ_OUT_OF_RANGE: replay [${sfrom}..${sto}] beyond stream head ${st.head_seq}')
		}
		// Stream 7 (L122/L125 — journal.md §4.4): an at-seq pin IS a
		// declaration, always-on: the pinned state needs the full genesis
		// prefix, so a retention-pruned chain refuses (CXER4991) instead of
		// silently folding a wrong state from the seam. Under a declared
		// :gapless floor an explicit `from` below the floor refuses the
		// same way.
		if spinned && st.base_seq > 0 {
			return cst_pin_refusal('journal:replay', 'at-seq-pinned', sto, st.base_seq,
				'fold-from over the covering snapshot reconstructs the pinned state')
		}
		if jrn_floor_declared(j, 'gapless') && st.base_seq > 0 && sfrom <= st.base_seq {
			return cst_pin_refusal('journal:replay', 'gapless', sfrom, st.base_seq,
				'read from above the retained floor, or fold-from over the covering snapshot')
		}
		// §3.8 (stream 8): a given valid-at engages the pre-fold projection.
		shas_vt, svt_ns, sverr, svok := jrn_opt_valid_at(opts)
		if !svok {
			return sverr
		}
		if shas_vt || has_up {
			sitems := jrn_state_collect_range_of(j, stream, st, sfrom, sto)
			suitems, suerr, suok := jrn_upcast_stage(sitems, has_up, chain, mut env)
			if !suok {
				return suerr
			}
			sout, sperr, spok := jrn_temporal_project(suitems, false, 0, shas_vt, svt_ns)
			if !spok {
				return sperr
			}
			mut sacc := init
			for entry in sout {
				sacc = apply_fn_value(fv, [sacc, entry], mut env) or { return err_to_node(err) }
			}
			return sacc
		}
		return jrn_fold_state_entries(j, stream, st, sfrom, sto, init, fv, mut env)
	}
	mut from := jrn_map_get_int(opts, 'from') or { 1 }
	mut to := jrn_map_get_int(opts, 'to') or { j.head_seq }
	mut pinned := false
	if at := jrn_map_get_int(opts, 'at-seq') {
		from = 1
		to = at
		pinned = true
	}
	if to > j.head_seq || from < 1 {
		return mk_err(jrn_err_seq_out_range, 'E_JOURNAL_SEQ_OUT_OF_RANGE: replay [${from}..${to}] beyond head ${j.head_seq}')
	}
	// Stream 7 (L122/L125): see the named-stream branch above.
	if pinned && j.base_seq > 0 {
		return cst_pin_refusal('journal:replay', 'at-seq-pinned', to, j.base_seq,
			'fold-from over the covering snapshot reconstructs the pinned state')
	}
	if jrn_floor_declared(j, 'gapless') && j.base_seq > 0 && from <= j.base_seq {
		return cst_pin_refusal('journal:replay', 'gapless', from, j.base_seq,
			'read from above the retained floor, or fold-from over the covering snapshot')
	}
	// §3.8 (stream 8): a given valid-at engages the pre-fold projection.
	has_vt, vt_ns, verr, vok := jrn_opt_valid_at(opts)
	if !vok {
		return verr
	}
	if has_vt || has_up {
		items := jrn_collect_range(j, from, to)
		uitems, uerr, uok := jrn_upcast_stage(items, has_up, chain, mut env)
		if !uok {
			return uerr
		}
		out, perr, pok := jrn_temporal_project(uitems, false, 0, has_vt, vt_ns)
		if !pok {
			return perr
		}
		mut acc := init
		for entry in out {
			acc = apply_fn_value(fv, [acc, entry], mut env) or { return err_to_node(err) }
		}
		return acc
	}
	return jrn_fold_entries(j, from, to, init, fv, mut env)
}

// jrn_dry_run previews an append WITHOUT committing: fold to head + one
// provisional $fn step over an uncommitted [entry seq=head+1 …]. Head unmoved.
fn jrn_dry_run(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 5 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: dry-run expects (journal, event, attribution, fn, init)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	event := args[1]
	attribution := args[2]
	fv := args[3]
	init := args[4]
	actor := jrn_map_get(attribution, 'actor') or { '' }
	authority := jrn_map_get(attribution, 'authority') or { '' }
	if actor == '' || authority == '' {
		return mk_err(jrn_err_attr_invalid, 'E_JOURNAL_ATTRIBUTION_INVALID: dry-run requires actor + authority')
	}
	if e := jrn_assert_pure(fv, mut env) {
		return e
	}
	// fold to head
	base := jrn_fold_entries(j, 1, j.head_seq, init, fv, mut env)
	if is_err_value(base) {
		return base
	}
	// build a PROVISIONAL (uncommitted) entry at seq=head+1
	seq := j.head_seq + 1
	prev_hash := j.head_hash
	ts := jrn_ts_for(cx.mk_element(cx.Element{ name: 'map' }), seq)
	// dry-run previews against the default stream (named-stream dry-run is a
	// deferred edge, §2.1.1 follow-on); pass '' → default canonical/build.
	// I1 row 11: the provisional preimage covers the payload ADDRESS the
	// real append would store — computed here WITHOUT persisting (put-doc
	// addresses are cx_text_hash of the canonical text, so the dry-run
	// hash equals the committed one byte-for-byte).
	payload_addr := cx.cx_text_hash(render_canonical(event)) or {
		return mk_err(jrn_err_event_unser, 'E_JOURNAL_EVENT_UNSERIALIZABLE')
	}
	canonical := jrn_canonical_bytes(seq, j.tenant, '', actor, authority, ts, prev_hash,
		payload_addr)
	hash := jrn_compute_hash(j.hash_algo, canonical) or {
		return mk_err(jrn_err_event_unser, 'E_JOURNAL_EVENT_UNSERIALIZABLE')
	}
	provisional := jrn_build_entry(seq, j.tenant, '', actor, authority, ts, prev_hash, hash,
		payload_addr)
	projected := apply_fn_value(fv, [base, provisional], mut env) or { return err_to_node(err) }
	// NOTHING persisted; head_seq/head_hash unmoved (§3.5).
	return cx.mk_element(cx.Element{
		name:  'dry-run'
		items: [
			cx.mk_element(cx.Element{
				name:  'state'
				items: [projected]
			}),
			provisional,
		]
	})
}

// jrn_snapshot folds to at-seq + signs the result + anchor (§3.7).
fn jrn_snapshot(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: snapshot expects (journal, fn, init)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	fv := args[1]
	init := args[2]
	opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	{
		mut jk, _, _ := jrn_get_open(args[0])
		if r := jrn_keep_refusal(mut jk, jrn_map_get(opts, 'stream') or { '' }, 'snapshot') {
			return r
		}
	}
	if e := jrn_assert_pure(fv, mut env) {
		return e
	}
	// Stream-scoped snapshot (§2.1.1): opts.stream snapshots a named stream's
	// chain; head/fold/anchor all resolve on that stream.
	stream := jrn_map_get(opts, 'stream') or { '' }
	is_def_snap := jrn_is_default(stream)
	// §4.8/§3.7 (stream 21, L147): opts.fold-id fills the reserved
	// signed-preimage slot — the snapshot CARRIES its fold identity (a
	// computation address: fn ⊕ chain ⊕ env), making the fold-from mismatch
	// check trustworthy. Omitted while unset.
	fold_id := jrn_map_get(opts, 'fold-id') or { '' }
	if fold_id != '' && !fold_id.contains(':') {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: fold-id must be a computation address (`${fold_id}` is not an address)')
	}
	// §3.7 (RULED: SEA-1): opts.upcast engages the §3.9 chain over the folded
	// prefix exactly as on fold — a snapshot UNDER THE CURRENT FOLD is
	// spellable when that fold includes a chain (fn or derived form).
	mut has_up := false
	mut chain := jrn_null()
	if c := jrn_map_get_node(opts, 'upcast') {
		if e := jrn_chain_check(c, mut env) {
			return e
		}
		has_up = true
		chain = c
	}
	// §3.7 multi-stream (stream 7 W6): a TENANT snapshot (no stream=) over a
	// journal WITH named streams records the SET of stream heads + member
	// states under one signature — the :at-head-set cut. The pre-W6 behavior
	// silently snapshotted the (possibly empty) default chain: a FALSE
	// artifact ([state 0] at genesis) presented as the tenant state — the
	// silent-wrong-answer class this stream closes (#714). A journal with no
	// named streams keeps the single default form byte-identically.
	jrn_named_all(j)
	if is_def_snap && j.named.len > 0 {
		// The SET preimage (§3.7) reserves NO fold-id slot — carrying one
		// would be a second signing epoch (the forbidden shape). Teach the
		// per-stream path instead of silently dropping the declaration.
		if fold_id != '' {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: the tenant SET snapshot preimage carries no fold-id slot — snapshot each stream (stream= + fold-id=) to record fold identity')
		}
		return jrn_snapshot_set(j, fv, init, opts, has_up, chain, mut env)
	}
	shead := if is_def_snap {
		j.head_seq
	} else {
		st := jrn_named_get(j, stream) or { &StreamState{} }
		st.head_seq
	}
	at_seq := jrn_map_get_int(opts, 'at-seq') or { shead }
	if at_seq > shead || at_seq < 0 {
		return mk_err(jrn_err_seq_out_range, 'E_JOURNAL_SEQ_OUT_OF_RANGE: snapshot at-seq ${at_seq} beyond head ${shead}')
	}
	// Stream 7 (L122/L125 — journal.md §4.4): a snapshot signs "state at
	// at-seq", which needs the full genesis prefix — on a retention-pruned
	// chain it refuses (CXER4991) rather than SIGNING a wrong state folded
	// from the seam. Always-on: the pin is the snapshot's own semantics.
	sbase := jrn_stream_base(j, stream)
	if sbase > 0 {
		return cst_pin_refusal('journal:snapshot', 'at-seq-pinned', at_seq, sbase,
			'snapshot the intact source chain, or fold-from over the covering snapshot')
	}
	state := if is_def_snap {
		jrn_fold_upcast_default(j, at_seq, init, fv, has_up, chain, mut env)
	} else {
		st := jrn_named_get(j, stream) or { &StreamState{} }
		jrn_fold_upcast_stream(j, stream, st, at_seq, init, fv, has_up, chain, mut env)
	}
	if is_err_value(state) {
		return state
	}
	anchor := if at_seq >= 1 {
		if is_def_snap {
			jrn_live_hash(j, at_seq)
		} else {
			st := jrn_named_get(j, stream) or { &StreamState{} }
			jrn_state_live_hash(j, stream, st, at_seq)
		}
	} else {
		jrn_genesis_prev
	}
	// Signing (§4.8): opts.signing-key (a hex-encoded ed25519 seed) signs;
	// opts.sign=false → an explicitly unsigned mem:// snapshot; absent key and
	// sign not false → CXER4614.
	sign_off := (jrn_map_get(opts, 'sign') or { '' }) == 'false'
	key_hex := jrn_signing_key(opts)
	if !sign_off && key_hex == '' {
		return mk_err(jrn_err_snap_unsigned, 'E_JOURNAL_SNAPSHOT_UNSIGNED: snapshot needs opts.signing-key (or opts.sign=false)')
	}
	// S6.4 (§3.7/§4.8): opts.signer records the UNSIGNED outer signer= hint —
	// meaningful only when a signature binds it, so an unsigned snapshot
	// carrying one is an authoring-time misuse (loud, like the absent-key
	// case), never a silently-ignored forgeable claim.
	mut signer := jrn_map_get(opts, 'signer') or { '' }
	if sign_off {
		if signer != '' {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: opts.signer on an unsigned snapshot (sign=false) — no signature binds the hint')
		}
		return jrn_build_snapshot(j.tenant, at_seq, stream, anchor, j.hash_algo, fold_id,
			false, '', '', '', state)
	}
	seed := jrn_hex_to_bytes(key_hex) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: signing-key must be hex')
	}
	if signer == '' {
		// Default (§3.7): the handle's own identity, recorded ONLY when it IS
		// the signing key's identity (the handle DID equals the key's derived
		// did:key) — a hint that could not verify is never manufactured, and
		// artifacts of every other existing flow stay byte-identical. rb.did
		// is the one identity slot both service wires fill from open-opts
		// xsp-did (the profile mirrors it into the session; the gRPC edge
		// signs each call with it).
		if ms := store_lookup(j.store_id) {
			if ms.remote != unsafe { nil } && ms.remote.did != '' {
				if ms.remote.did == (did_key_from_seed(seed) or { '' }) {
					signer = ms.remote.did
				}
			}
		}
	}
	canonical := jrn_snapshot_canonical(state, at_seq, stream, anchor, j.hash_algo, fold_id)
	sig_hex := jrn_sign(canonical, seed) or {
		return mk_err(jrn_err_snap_sig, 'E_JOURNAL_SNAPSHOT_SIG_INVALID: signing failed')
	}
	// derive the verify key from the seed via crypto keypair-from-seed: the
	// ed25519 public key is the seed's derived public. We re-derive by signing
	// a known value is not enough; instead persist the supplied public via
	// opts.verify-key if provided, else derive from the seed.
	pub_hex := jrn_map_get(opts, 'verify-key') or { jrn_derive_pub(seed) or { '' } }
	return jrn_build_snapshot(j.tenant, at_seq, stream, anchor, j.hash_algo, fold_id,
		true, sig_hex, pub_hex, signer, state)
}

// jrn_resnapshot — the L147 maintenance discipline as a verb (§3.7,
// RULED: SEA-1): re-derive $snapshot at its OWN at-seq/stream under the
// CURRENT fold quadruple (fn, init, opts.upcast chain, opts.fold-id),
// signing per §4.8. Idempotent when the snapshot already carries the
// declared identity (SEA-1f — nothing landed, nothing re-derives). All
// refusals are existing codes; resnapshot mints none.
fn jrn_resnapshot(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 4 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: resnapshot expects (journal, fn, init, snapshot)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	_ = j
	if !args[3].is_element() {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: resnapshot expects a [snapshot]')
	}
	snap := args[3].element()
	if snap.name != 'snapshot' {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: not a [snapshot]')
	}
	opts := if args.len > 4 { args[4] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	if jrn_snapshot_is_set(snap) {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: resnapshot consumes a single-stream snapshot — re-derive each member per stream (stream= + at-seq pin its chain)')
	}
	want_id := jrn_map_get(opts, 'fold-id') or { '' }
	if want_id == '' || !want_id.contains(':') {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: resnapshot requires opts.fold-id — the CURRENT fold identity (a computation address) to stamp on the re-derived snapshot')
	}
	// Idempotent (SEA-1f): the snapshot already carries the declared identity.
	if jrn_snapshot_attr(snap, 'fold-id') == want_id {
		return cx.mk_element(snap)
	}
	// The OLD snapshot must verify against the chain before anything
	// re-derives (anchor → CXER4615; signature, when present → CXER4613).
	valid, reason := jrn_snapshot_check(j, snap)
	if !valid {
		if reason == 'signature-invalid' {
			return mk_err(jrn_err_snap_sig, 'E_JOURNAL_SNAPSHOT_SIG_INVALID: forged/corrupt snapshot signature')
		}
		return mk_err(jrn_err_snap_seq, 'E_JOURNAL_SNAPSHOT_SEQ_MISMATCH: snapshot diverges from the chain (${reason})')
	}
	at_seq := jrn_snapshot_attr(snap, 'at-seq').int()
	stream := jrn_snapshot_attr(snap, 'stream')
	// Re-derive: jrn_snapshot at the SAME at-seq/stream, with the caller's
	// signing + upcast + fold-id opts riding through (pruned prefix / uncovered
	// entries / unsigned tier all refuse per the snapshot rules).
	nopts := jrn_opts_override(opts, at_seq, stream)
	return jrn_snapshot([args[0], args[1], args[2], nopts], mut env)
}

// jrn_opts_override copies an opts map, pinning at-seq (and stream when
// non-default) — the resnapshot → snapshot handoff.
fn jrn_opts_override(opts cx.Node, at_seq int, stream string) cx.Node {
	mut items := []cx.MapEntry{}
	for e in opts.map_entries() {
		if e.key_str() in ['at-seq', 'stream'] {
			continue
		}
		items << e
	}
	if opts.is_element() {
		for it in opts.element().items {
			if it.is_element() && it.element().name in ['at-seq', 'stream'] {
				continue
			}
			if it.is_element() && it.element().items.len > 0 {
				items << cx.mk_entry(it.element().name, it.element().items[0])
			}
		}
		// an attribute-form opts element carries its keys as attrs; a map
		// has no attribute plane, so they ride through as string entries —
		// exactly what jrn_map_get read off them.
		for a in opts.element().attrs {
			if a.name in ['at-seq', 'stream'] {
				continue
			}
			items << cx.mk_entry(a.name, jrn_str(cx.scalar_value_str_public(a.value)))
		}
	}
	items << cx.mk_entry('at-seq', jrn_int(at_seq))
	if !jrn_is_default(stream) {
		items << cx.mk_entry('stream', jrn_str(stream))
	}
	return cx.mk_map(items)
}

// jrn_snapshot_set folds + signs the §3.7 tenant SET snapshot (see the
// builders above). Members: the default chain first (when non-empty), then
// every non-empty named stream sorted by name — a deterministic cut order.
// A retention-pruned member refuses CXER4991 exactly like the single form
// (a set state needs every member's full prefix). opts.at-seq is refused:
// the set cuts at the heads; pin a single stream with stream= + at-seq.
fn jrn_snapshot_set(j &Journal, fv cx.Node, init cx.Node, opts cx.Node, has_up bool, chain cx.Node, mut env MatchEnv) ?cx.Node {
	if _ := jrn_map_get_int(opts, 'at-seq') {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: a tenant set snapshot cuts at the stream heads — pin a single stream with stream= + at-seq')
	}
	mut members := []cx.Element{}
	if j.head_seq > 0 {
		if j.base_seq > 0 {
			return cst_pin_refusal('journal:snapshot', 'at-seq-pinned', j.head_seq, j.base_seq,
				'snapshot the intact source chain, or fold-from over the covering snapshot')
		}
		state := jrn_fold_upcast_default(j, j.head_seq, init, fv, has_up, chain, mut env)
		if is_err_value(state) {
			return state
		}
		members << jrn_set_member('', j.head_seq, jrn_live_hash(j, j.head_seq), state)
	}
	jrn_named_all(j)
	mut names := j.named.keys()
	names.sort()
	for name in names {
		st := jrn_named_get(j, name) or { continue }
		if st.head_seq < 1 {
			continue
		}
		if st.base_seq > 0 {
			return cst_pin_refusal('journal:snapshot', 'at-seq-pinned', st.head_seq, st.base_seq,
				'snapshot the intact source chain, or fold-from over the covering snapshot')
		}
		state := jrn_fold_upcast_stream(j, name, st, st.head_seq, init, fv, has_up,
			chain, mut env)
		if is_err_value(state) {
			return state
		}
		members << jrn_set_member(name, st.head_seq, jrn_state_live_hash(j, name, st, st.head_seq),
			state)
	}
	// Signing — the single form's §4.8 rules verbatim, over the SET canonical.
	sign_off := (jrn_map_get(opts, 'sign') or { '' }) == 'false'
	key_hex := jrn_signing_key(opts)
	if !sign_off && key_hex == '' {
		return mk_err(jrn_err_snap_unsigned, 'E_JOURNAL_SNAPSHOT_UNSIGNED: snapshot needs opts.signing-key (or opts.sign=false)')
	}
	mut signer := jrn_map_get(opts, 'signer') or { '' }
	if sign_off {
		if signer != '' {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: opts.signer on an unsigned snapshot (sign=false) — no signature binds the hint')
		}
		return jrn_build_snapshot_set(j.tenant, j.hash_algo, false, '', '', '', members)
	}
	seed := jrn_hex_to_bytes(key_hex) or {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: signing-key must be hex')
	}
	if signer == '' {
		if ms := store_lookup(j.store_id) {
			if ms.remote != unsafe { nil } && ms.remote.did != '' {
				if ms.remote.did == (did_key_from_seed(seed) or { '' }) {
					signer = ms.remote.did
				}
			}
		}
	}
	canonical := jrn_snapshot_set_canonical(members, j.hash_algo)
	sig_hex := jrn_sign(canonical, seed) or {
		return mk_err(jrn_err_snap_sig, 'E_JOURNAL_SNAPSHOT_SIG_INVALID: signing failed')
	}
	pub_hex := jrn_map_get(opts, 'verify-key') or { jrn_derive_pub(seed) or { '' } }
	return jrn_build_snapshot_set(j.tenant, j.hash_algo, true, sig_hex, pub_hex, signer,
		members)
}

// jrn_build_snapshot_set assembles the SET artifact: [snapshot tenant=
// hash-algo= sig-algo= … [h …]…] — no top-level at-seq/anchor-hash (the
// members carry the cut); the [h] children are the SAME elements the
// canonical signed, so verify re-renders them byte-identically.
fn jrn_build_snapshot_set(tenant string, algo string, signed bool, sig_hex string, pub_hex string, signer string, members []cx.Element) cx.Node {
	mut attrs := [
		cx.Attribute{
			name:  'tenant'
			value: cx.sv_of(tenant)
		},
		cx.Attribute{
			name:  'hash-algo'
			value: cx.sv_of(algo)
		},
	]
	if signed {
		attrs << cx.Attribute{
			name:  'sig-algo'
			value: cx.sv_of('ed25519')
		}
		attrs << cx.Attribute{
			name:  'signature'
			value: cx.sv_of(sig_hex)
		}
		attrs << cx.Attribute{
			name:  'verify-key'
			value: cx.sv_of(pub_hex)
		}
		if signer != '' {
			attrs << cx.Attribute{
				name:  'signer'
				value: cx.sv_of(signer)
			}
		}
	} else {
		attrs << cx.Attribute{
			name:  'sig-algo'
			value: cx.sv_of('none')
		}
	}
	mut items := []cx.Node{}
	for m in members {
		items << cx.mk_element(m)
	}
	return cx.mk_element(cx.Element{
		name:  'snapshot'
		attrs: attrs
		items: items
	})
}

// jrn_derive_pub derives the ed25519 public key (hex) from a 32-byte seed via
// crypto.ed25519 (the public is derived from the seed by the RFC-8032 key
// expansion — no fresh randomness).
fn jrn_derive_pub(seed []u8) ?string {
	if seed.len != 32 {
		return none
	}
	priv := ed25519.new_key_from_seed(seed)
	pubkey := priv.public_key()
	return []u8(pubkey).hex()
}

fn jrn_fold_from(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: fold-from expects (journal, snapshot, fn)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	if !args[1].is_element() {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: fold-from expects a [snapshot]')
	}
	snap := args[1].element()
	if snap.name != 'snapshot' {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: not a [snapshot]')
	}
	fv := args[2]
	if e := jrn_assert_pure(fv, mut env) {
		return e
	}
	opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	// §3.7 SET form (stream 7 W6): fold-from consumes a SINGLE-stream
	// snapshot — a set member carries its own [state] and position, and the
	// tenant-wide composition of member states is the CALLER's (§3.4: the
	// journal cannot merge opaque user states). The refusal teaches the
	// consumption path instead of guessing a merge.
	if jrn_snapshot_is_set(snap) {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: fold-from consumes a single-stream snapshot — a set snapshot member carries its own [state] and at-seq; fold each member forward with fold-slice (from=at-seq+1, init=the member state) and compose per §3.4')
	}
	// §3.7/§4.8 (stream 21, L147): the fold-identity check — CONDITIONAL on
	// the caller declaring its current fold. A declared fold-id against a
	// snapshot carrying a DIFFERENT identity, or carrying NONE, is the loud
	// typed mismatch: the snapshot is frozen output of some other fold and
	// silently-stale state is the exact data-loss shape this closes.
	// Undeclared keeps the shipped path byte-identically.
	want_id := jrn_map_get(opts, 'fold-id') or { '' }
	if want_id != '' {
		snap_id := jrn_snapshot_attr(snap, 'fold-id')
		if snap_id == '' {
			return mk_err(jrn_err_fold_id, 'E_JOURNAL_FOLD_ID_MISMATCH: the snapshot carries no fold identity (declared ${want_id}) — re-derive it under the current fold with [\$journal:resnapshot] (§3.7)')
		}
		if snap_id != want_id {
			return mk_err(jrn_err_fold_id, 'E_JOURNAL_FOLD_ID_MISMATCH: snapshot fold ${snap_id} != declared ${want_id} — re-derive it under the current fold with [\$journal:resnapshot] (§3.7)')
		}
	}
	// §3.9: the upcast chain covers the TAIL entries (the snapshotted prefix
	// is already state — a vocabulary change there is exactly what the
	// fold-id check above refuses).
	mut has_up := false
	mut chain := jrn_null()
	if c := jrn_map_get_node(opts, 'upcast') {
		if e := jrn_chain_check(c, mut env) {
			return e
		}
		has_up = true
		chain = c
	}
	// snapshot-verify against the chain BEFORE folding (§3.7).
	valid, reason := jrn_snapshot_check(j, snap)
	if !valid {
		if reason == 'signature-invalid' {
			return mk_err(jrn_err_snap_sig, 'E_JOURNAL_SNAPSHOT_SIG_INVALID: forged/corrupt snapshot signature')
		}
		return mk_err(jrn_err_snap_seq, 'E_JOURNAL_SNAPSHOT_SEQ_MISMATCH: snapshot diverges from the chain (${reason})')
	}
	at_seq := jrn_snapshot_attr(snap, 'at-seq').int()
	state := jrn_snapshot_state(snap)
	stream := jrn_snapshot_attr(snap, 'stream')
	// fold ONLY entries at-seq+1 .. head onto the snapshot state, on the snapshot's stream.
	if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return state }
		if has_up {
			sitems := jrn_state_collect_range_of(j, stream, st, at_seq + 1, st.head_seq)
			uitems, uerr, uok := jrn_upcast_stage(sitems, true, chain, mut env)
			if !uok {
				return uerr
			}
			mut acc := state
			for entry in uitems {
				acc = apply_fn_value(fv, [acc, entry], mut env) or { return err_to_node(err) }
			}
			return acc
		}
		return jrn_fold_state_entries(j, stream, st, at_seq + 1, st.head_seq, state, fv, mut env)
	}
	if has_up {
		items := jrn_collect_range(j, at_seq + 1, j.head_seq)
		uitems, uerr, uok := jrn_upcast_stage(items, true, chain, mut env)
		if !uok {
			return uerr
		}
		mut acc := state
		for entry in uitems {
			acc = apply_fn_value(fv, [acc, entry], mut env) or { return err_to_node(err) }
		}
		return acc
	}
	return jrn_fold_entries(j, at_seq + 1, j.head_seq, state, fv, mut env)
}

// ── bundled module source ──────────────────────────────────────────────────
//
// The canonical cx-platform/journal surface (stdlib/journal.cx) is embedded
// as stdlib_src_journal in Ring-1 stdlib_bundle.v with the other bundle
// sources (relocated at I3 seam H). Bodies forward to the native
// primitives above. The $fn-taking verbs forward to `journal-*` names
// reached via the eval.v env-hook (journal_stdlib_builtin_env); the rest
// reach the env-free journal_stdlib_builtin chain.

// ── stream 20 (#692): legal holds — the Lane-2 hold claim + the hold-stream ──
//
// A legal hold is a SIGNED Lane-2 `[legal-hold]` claim VALUE, journaled to the
// reserved per-tenant hold-stream (erasure_compliance §8): it binds from its
// journaled position onward — a hold not yet journaled does not bind (the
// honest rule). Enforcement is W4's erase-subject PRECONDITION (hold-beats-
// shred; the head pin + commit-lock re-check); this surface is the substrate:
// write-time validation (an unbindable hold must never be RECORDED — the
// §2.11 write-time posture; entries are immutable, so a malformed hold would
// poison the stream forever) and the fail-closed load (defense-in-depth: a
// malformed hold reached some other way fails LOUD at load, never a skip —
// the lineage-path posture).
//
// Claim shape (Ring-0 vocabulary, erasure_compliance §9):
//   [legal-hold [subject "…"]|[hash "sha2-256:…"] [signer "did:…"] [at "…"]
//               [sig alg=:ed25519 value=<128-hex> key=<64-hex pub>]]
// The signature covers the claim's STRICT CANONICAL TEXT with the [sig] child
// removed (the detached-signature pattern). Verification proves the claim was
// signed by the holder of `key`; binding `key` to the named signer identity
// is authz/vc's domain (the §2.6 attribution posture) — the load reports
// both, verbatim.

const jrn_hold_stream = 'cx:legal-hold'
const jrn_err_hold_invalid = 'cx-err:CXER4620' // E_ERASURE_HOLD_INVALID

struct JrnHold {
	seq     int
	subject string
	hash    string
	signer  string
	at      string
}

fn jrn_hold_child_text(e cx.Element, name string) string {
	for it in e.items {
		if it.is_element() && it.element().name == name {
			if it.element().items.len > 0 {
				v := it.element().items[0]
				if v.is_scalar_node() {
					return cx.scalar_value_str_public(v.scalar_node().value)
				}
				// a store-rehydrated (parsed) claim carries string items as
				// TextNode — same text, different node kind.
				if v.is_text_node() {
					return v.text_node().value
				}
			}
			return ''
		}
	}
	return ''
}

// jrn_hold_parse validates ONE hold claim fail-closed: shape (exactly one
// scope of [subject]/[hash]; non-empty [signer] + [at]) and the detached
// ed25519 signature. The error text is the reason the hold cannot bind.
fn jrn_hold_parse(payload cx.Node) !JrnHold {
	if !payload.is_element() {
		return error('payload is not a [legal-hold] element')
	}
	e := payload.element()
	if e.name != 'legal-hold' {
		return error('payload is not a [legal-hold] element')
	}
	subject := jrn_hold_child_text(e, 'subject')
	hashv := jrn_hold_child_text(e, 'hash')
	if (subject == '') == (hashv == '') {
		return error('scope must be exactly one of [subject …] / [hash …]')
	}
	signer := jrn_hold_child_text(e, 'signer')
	if signer == '' {
		return error('missing [signer …]')
	}
	at := jrn_hold_child_text(e, 'at')
	if at == '' {
		return error('missing [at …]')
	}
	mut sig_val := ''
	mut sig_key := ''
	mut sig_alg := 'ed25519'
	mut found := false
	mut sans := cx.Element{
		name:  e.name
		attrs: e.attrs
	}
	for it in e.items {
		if it.is_element() && it.element().name == 'sig' {
			found = true
			for a in it.element().attrs {
				match a.name {
					'value' { sig_val = cx.scalar_value_str_public(a.value) }
					'key' { sig_key = cx.scalar_value_str_public(a.value) }
					'alg' { sig_alg = cx.scalar_value_str_public(a.value).trim_string_left(':') }
					else {}
				}
			}
			continue
		}
		sans.items << it
	}
	if !found || sig_val == '' || sig_key == '' {
		return error('missing/incomplete [sig value= key=] — an unsigned hold binds nothing (fail-closed)')
	}
	if sig_alg != 'ed25519' {
		return error('unsupported hold signature algorithm `${sig_alg}`')
	}
	pub_bytes := jrn_hex_to_bytes(sig_key) or { return error('sig key= is not hex') }
	rendered := render_canonical(cx.mk_element(sans))
	preimage := cx.cx_text_canonical(rendered) or {
		return error('claim does not canonicalize: ${err.msg()}')
	}
	if !jrn_snapshot_verify_sig(preimage, sig_val, pub_bytes) {
		return error('signature does not verify over the claim canonical text (sans [sig])')
	}
	return JrnHold{
		seq:     0
		subject: subject
		hash:    hashv
		signer:  signer
		at:      at
	}
}

// jrn_legal_holds implements [$journal:legal-holds $j $opts] — the hold-stream
// load: every retained hold entry validates fail-closed (CXER4620 naming seq
// — never a skip), the result carries the stream head (the position W4's
// erase precondition pins) and each binding hold's coordinates. opts filter:
// {subject: "…"} / {hash: "…"}.
fn jrn_legal_holds(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: legal-holds expects (journal, opts?)')
	}
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{
			name: 'map'
		}) }
	f_subject := jrn_map_get(opts, 'subject') or { '' }
	f_hash := jrn_map_get(opts, 'hash') or { '' }
	jrn_refresh_head(mut j, jrn_hold_stream)
	mut head := 0
	mut items := []cx.Node{}
	if st := jrn_named_get(j, jrn_hold_stream) {
		head = st.head_seq
		items = jrn_state_collect_range_of(j, jrn_hold_stream, st, 1, st.head_seq)
	}
	mut holds := []cx.Node{}
	for it in items {
		mut seq := 0
		mut claim := cx.mk_element(cx.Element{})
		if it.is_element() {
			for a in it.element().attrs {
				if a.name == 'seq' {
					seq = cx.scalar_value_str_public(a.value).int()
				}
			}
			for ch in it.element().items {
				if ch.is_element() && ch.element().name == 'event' {
					if ch.element().items.len > 0 {
						claim = ch.element().items[0]
					}
				}
			}
		}
		h := jrn_hold_parse(claim) or {
			return mk_err(jrn_err_hold_invalid, 'E_ERASURE_HOLD_INVALID: hold-stream entry seq=${seq}: ${err.msg()} — a hold that cannot bind fails LOUD at load, never a skip (erasure_compliance §8)')
		}
		if f_subject != '' && h.subject != f_subject {
			continue
		}
		if f_hash != '' && h.hash != f_hash {
			continue
		}
		mut attrs := [
			cx.Attribute{
				name:  'seq'
				value: cx.sv_of(i64(seq))
			},
		]
		if h.subject != '' {
			attrs << cx.Attribute{
				name:  'subject'
				value: cx.sv_of(h.subject)
			}
		} else {
			attrs << cx.Attribute{
				name:  'hash'
				value: cx.sv_of(h.hash)
			}
		}
		attrs << cx.Attribute{
			name:  'signer'
			value: cx.sv_of(h.signer)
		}
		attrs << cx.Attribute{
			name:  'at'
			value: cx.sv_of(h.at)
		}
		holds << cx.mk_element(cx.Element{
			name:  'hold'
			attrs: attrs
		})
	}
	return cx.mk_element(cx.Element{
		name:  'holds'
		attrs: [
			cx.Attribute{
				name:  'stream'
				value: cx.sv_of(jrn_hold_stream)
			},
			cx.Attribute{
				name:  'head'
				value: cx.sv_of(i64(head))
			},
			cx.Attribute{
				name:  'count'
				value: cx.sv_of(i64(holds.len))
			},
		]
		items: holds
	})
}

// ── stream 20 (#692): erase-subject — the recorded RTBF command + shred walk ──
//
// The M5 worked example's verb (erasure_compliance §7): an RTBF request is
// RECORDED as an `[erase-subject]` command entry on the reserved per-tenant
// stream below (attributed — actor + authority journaled), and only then
// EXECUTED: the KMS destroy is strictly POST-COMMIT (the forward-only pivot,
// M30 — once the record commits with the hold pin satisfied, no later hold
// can bind that shred, by position, visibly). The journaled record is also
// the command's DURABLE dedup record (audit M31): a resubmission for the
// same subject answers `[deduped <the recorded report>]` and re-runs only
// the idempotent walk (self-heal — never a second destructive act). The
// eval-layer `[idempotent]` clause is deliberately NOT used here: its
// derived key is subject-derivable (the digest oracle M31 forbids) and its
// registry is in-process only; the record's `request=` id is the opaque
// CSPRNG token, and records are seq-keyed journal entries — no
// subject-keyed digest namespace exists.
//
// The hold precondition (§8, M30): an UNLOCKED pass loads the hold stream
// fail-closed and pins its head; the store op-lock is then held for the
// WHOLE command (the #779/#628 posture — every append on this root
// serializes on it, so it IS the writing commit lock) and the holds
// re-validate under it against the full enumerated doc scope. A binding
// hold refuses CXER4621 — atomically: the shred-generation never advances,
// so no snapshot goes stale and no re-snapshot is forced (the "blocks shred
// AND re-snapshot" suspension is structural).

const jrn_erase_stream = 'cx:erasure'
const jrn_err_held = 'cx-err:CXER4621' // E_ERASURE_HELD
const jrn_err_erasure_reserved = 'cx-err:CXER4622' // E_ERASURE_RECORD_RESERVED
const jrn_err_audit_reserved = 'cx-err:CXER4623' // E_AUDIT_RECORD_RESERVED (RULED: 1422-b)

// jrn_shred_gen_alias names the per-tenant shred-generation meta doc — the
// ENV-quadrant input (§7): callers bind it into their fold identity, so a
// committed shred moves every current fold-id and the CXER4640 staleness
// machinery invalidates pre-shred snapshots with no new mechanism.
fn jrn_shred_gen_alias(tenant string) string {
	return 'cx-journal/shred-generation/${tenant}'
}

fn jrn_shred_generation_read(store_id int, tenant string) int {
	e := jrn_get_meta_doc(store_id, jrn_shred_gen_alias(tenant)) or { return 0 }
	if e.name != 'shred-generation' {
		return 0
	}
	return e.attr('value').int()
}

// jrn_shred_generation implements [$journal:shred-generation $j] — the
// tenant's current shred-generation (0 before any committed erase).
fn jrn_shred_generation(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: shred-generation expects (journal)')
	}
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	return jrn_int(i64(jrn_shred_generation_read(j.store_id, j.tenant)))
}

// jrn_erase_binding_hold loads + validates the hold stream FAIL-CLOSED
// (CXER4620 on any unbindable entry — never a skip) and returns the stream
// head plus the first hold binding this erase: subject-scoped match on
// `subject`, or hash-scoped match against the enumerated doc set.
fn jrn_erase_binding_hold(mut j Journal, subject string, docs []string) !(int, JrnHold, bool) {
	jrn_refresh_head(mut j, jrn_hold_stream)
	mut head := 0
	mut items := []cx.Node{}
	if st := jrn_named_get(j, jrn_hold_stream) {
		head = st.head_seq
		items = jrn_state_collect_range_of(j, jrn_hold_stream, st, 1, st.head_seq)
	}
	for it in items {
		mut seq := 0
		mut claim := cx.mk_element(cx.Element{})
		if it.is_element() {
			for a in it.element().attrs {
				if a.name == 'seq' {
					seq = cx.scalar_value_str_public(a.value).int()
				}
			}
			for ch in it.element().items {
				if ch.is_element() && ch.element().name == 'event' {
					if ch.element().items.len > 0 {
						claim = ch.element().items[0]
					}
				}
			}
		}
		h := jrn_hold_parse(claim) or {
			return error('hold-stream entry seq=${seq}: ${err.msg()} — a hold that cannot bind fails LOUD, never a skip (erasure_compliance §8)')
		}
		bh := JrnHold{
			seq:     seq
			subject: h.subject
			hash:    h.hash
			signer:  h.signer
			at:      h.at
		}
		if bh.subject != '' && bh.subject == subject {
			return head, bh, true
		}
		if bh.hash != '' && bh.hash in docs {
			return head, bh, true
		}
	}
	return head, JrnHold{}, false
}

// jrn_erase_held_err builds the loud typed refusal naming the hold claim,
// holder, and scope (§8: hold-beats-shred; never a partial shred).
fn jrn_erase_held_err(h JrnHold, subject string) cx.Node {
	scope := if h.subject != '' { 'subject `${h.subject}`' } else { 'hash `${h.hash}`' }
	return mk_err(jrn_err_held, 'E_ERASURE_HELD: erase-subject `${subject}` refused — legal hold at ${jrn_hold_stream} seq=${h.seq} by ${h.signer} (at ${h.at}) binds ${scope}; hold-beats-shred, and the hold suspends the forced re-snapshot with it (erasure_compliance §8)')
}

// jrn_erase_child_text — child-element text on a (possibly store-rehydrated)
// record; the jrn_hold_child_text pattern.
fn jrn_erase_child_text(e cx.Element, name string) string {
	return jrn_hold_child_text(e, name)
}

// jrn_erasure_record_for scans the reserved stream for the committed record
// matching (subject, request) — the durable dedup lookup (M31): a
// RESUBMISSION carries the same opaque request token and answers
// `[deduped …]`; a NEW request for the same subject is a NEW command (data
// re-landed after an earlier erase must be erasable — the earlier record
// must never absorb every future RTBF act, which is exactly the
// subject-keyed behavior M31 forbids). Returns (record payload, entry
// envelope, found).
fn jrn_erasure_record_for(mut j Journal, subject string, request string) (cx.Element, cx.Element, bool) {
	jrn_refresh_head(mut j, jrn_erase_stream)
	st := jrn_named_get(j, jrn_erase_stream) or { return cx.Element{}, cx.Element{}, false }
	items := jrn_state_collect_range_of(j, jrn_erase_stream, st, 1, st.head_seq)
	for it in items {
		if it.is_element() {
			for ch in it.element().items {
				if ch.is_element() && ch.element().name == 'event' && ch.element().items.len > 0 {
					payload := ch.element().items[0]
					if payload.is_element() && payload.element().name == 'erase-subject' {
						if jrn_erase_child_text(payload.element(), 'subject') == subject
							&& jrn_erase_child_text(payload.element(), 'request') == request {
							return *payload.element(), *it.element(), true
						}
					}
				}
			}
		}
	}
	return cx.Element{}, cx.Element{}, false
}

// jrn_erase_targets opens every non-disposed store the segment index names
// (predecessors + their archive copies — §7 "rotation targets + segment
// index, archived predecessors, archive= stores"). Fail-closed: a
// non-disposed segment store that will not open is a LOUD error (missing an
// enumerated surface is a compliance failure); a disposed one counts
// visibly. Returns (handles, urls, disposed-count).
fn jrn_erase_targets(mut j Journal, enc_key_id string) !([]cx.Node, []string, int) {
	mut handles := []cx.Node{}
	mut urls := []string{}
	mut disposed := 0
	segs := jrn_read_segment_index(j.store_id, j.tenant)
	for s in segs {
		if !s.is_element() {
			continue
		}
		se := s.element()
		mut targets := []string{}
		if se.attr('disposed') == 'true' {
			disposed++
		} else {
			u := se.attr('store')
			if u != '' {
				targets << u
			}
		}
		at := se.attr('archived-to')
		if at != '' {
			targets << at
		}
		for u in targets {
			if u in urls {
				continue
			}
			mut auth := map[string]string{}
			if enc_key_id != '' {
				auth['encrypt-key-id'] = enc_key_id
			}
			h := store_open_impl(u, '', '', false, true, auth)
			if is_err_value(h) {
				jrn_erase_close_targets(handles)
				return error('sealed segment store ${store_url_redact_userinfo(u)} did not open — the shred walk must reach every enumerated surface (erasure_compliance §7): ${svc_err_text(h)}')
			}
			// A sealed segment is never empty (rotation moves entries + their
			// pointers into it) — but file:// stores CREATE on open, so a
			// missing predecessor would silently open as a fresh empty store
			// and read as "clean". Fail closed: an empty open here means the
			// sealed segment store is MISSING, not erased.
			mut pms, _, pok := store_get_open(h)
			if pok && store_root_count(pms) == 0 && store_alias_count(pms) == 0 && pms.erased.len == 0 {
				store_stdlib_builtin_inner('store-close', [h]) or { cx.mk_element(cx.Element{}) }
				jrn_erase_close_targets(handles)
				return error('sealed segment store ${store_url_redact_userinfo(u)} opened EMPTY — the recorded segment is missing (a file:// open creates a fresh store); record its disposition (journal-segment-disposed) or restore it: the shred walk must reach every enumerated surface (erasure_compliance §7)')
			}
			handles << h
			urls << u
		}
	}
	return handles, urls, disposed
}

// jrn_shred_report builds the §9.1-shaped balanced report:
// docs = erased + already-erased.
fn jrn_shred_report(subject string, request string, docs int, erased int, already int, subject_keys int, derived int, checkpoints int, dedup int, stores int, disposed int, generation int, holds_head int) cx.Element {
	return cx.Element{
		name:  'shred-report'
		attrs: [
			cx.Attribute{
				name:  'subject'
				value: cx.sv_of(subject)
			},
			cx.Attribute{
				name:  'request'
				value: cx.sv_of(request)
			},
			cx.Attribute{
				name:  'docs'
				value: cx.sv_of(i64(docs))
			},
			cx.Attribute{
				name:  'erased'
				value: cx.sv_of(i64(erased))
			},
			cx.Attribute{
				name:  'already-erased'
				value: cx.sv_of(i64(already))
			},
			cx.Attribute{
				name:  'subject-keys'
				value: cx.sv_of(i64(subject_keys))
			},
			cx.Attribute{
				name:  'derived'
				value: cx.sv_of(i64(derived))
			},
			cx.Attribute{
				name:  'checkpoints'
				value: cx.sv_of(i64(checkpoints))
			},
			cx.Attribute{
				name:  'dedup-records'
				value: cx.sv_of(i64(dedup))
			},
			cx.Attribute{
				name:  'stores'
				value: cx.sv_of(i64(stores))
			},
			cx.Attribute{
				name:  'disposed'
				value: cx.sv_of(i64(disposed))
			},
			cx.Attribute{
				name:  'generation'
				value: cx.sv_of(i64(generation))
			},
			cx.Attribute{
				name:  'holds-head'
				value: cx.sv_of(i64(holds_head))
			},
		]
	}
}

// jrn_erase_close_targets closes the walk's opened segment handles.
fn jrn_erase_close_targets(handles []cx.Node) {
	for h in handles {
		store_stdlib_builtin_inner('store-close', [h]) or { cx.mk_element(cx.Element{}) }
	}
}

// jrn_erase_walk_all runs the per-store walk over the hot store + every
// opened segment handle. The report is the committed PLAN (deterministic
// under the held lock); the walk's own counts converge on it, so only its
// errors surface. `at`/`actor`/`authority` attribute the tombstones (the
// committed record's coordinates).
fn jrn_erase_walk_all(mut msh MemStore, handles []cx.Node, subject string, request string, actor string, authority string, at string, needles []string) ! {
	store_erase_subject_walk(mut msh, subject, request, actor, authority, at, needles)!
	for h in handles {
		mut pms, _, pok := store_get_open(h)
		if !pok {
			return error('sealed segment handle unusable mid-walk')
		}
		store_erase_subject_walk(mut pms, subject, request, actor, authority, at, needles)!
	}
}

// jrn_erase_subject implements [$journal:erase-subject $j $subject
// $attribution $opts?] — see the section comment above.
fn jrn_erase_subject(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: erase-subject expects (journal, subject, attribution, opts?)')
	}
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	if j.read_only {
		return mk_err(jrn_err_read_only, 'E_JOURNAL_READ_ONLY: erase-subject on a read-only journal')
	}
	subject := jrn_arg_str(args[1]) or { '' }
	if subject == '' {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: erase-subject needs a non-empty subject id')
	}
	attribution := args[2]
	actor := jrn_map_get(attribution, 'actor') or { '' }
	authority := jrn_map_get(attribution, 'authority') or { '' }
	if actor == '' || authority == '' {
		return mk_err(jrn_err_attr_invalid, 'E_JOURNAL_ATTRIBUTION_INVALID: erase-subject requires non-empty actor + authority — the erasure act is journaled with declared authority (erasure_compliance §7)')
	}
	opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{
			name: 'map'
		}) }
	mut request := jrn_map_get(opts, 'request') or { '' }
	if request == '' {
		rb := crypto_random_octets(16) or { []u8{} }
		if rb.len < 16 {
			return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: erase-subject could not mint the CSPRNG request token')
		}
		request = 'shred-${rb.hex()}'
	}
	mut msh := store_lookup(j.store_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: backing store is gone')
	}
	if store_remote_active(msh) {
		return mk_err('cx-err:CXER1144', 'E_STORE_SUBJECT_UNSUPPORTED: erase-subject is a local-custody act — erasure over the wire is the stream-4/9 joint surface; erase on the daemon host')
	}
	if _ := store_objwire_client(msh) {
		return mk_err('cx-err:CXER1144', 'E_STORE_SUBJECT_UNSUPPORTED: erase-subject is a local-custody act — erasure over the wire is the stream-4/9 joint surface; erase on the daemon host')
	}
	// ── the UNLOCKED precondition pass: the hold-stream head PINS here (M30);
	//    a subject-scoped hold fails fast. Hash-scoped holds re-check below
	//    against the full doc scope, under the lock.
	pin_head, pin_hold, pin_found := jrn_erase_binding_hold(mut j, subject, []string{}) or {
		return mk_err(jrn_err_hold_invalid, 'E_ERASURE_HOLD_INVALID: ${err.msg()}')
	}
	if pin_found {
		return jrn_erase_held_err(pin_hold, subject)
	}
	// ── the writing commit lock: the WHOLE command serializes on the backing
	//    store's op-lock (#628/#779) — no hold, no sibling append, and no
	//    concurrent erase can interleave between re-check, commit, and walk.
	store_lock_enter(mut msh)
	defer {
		store_lock_exit(mut msh)
	}
	// The durable dedup record (M31): a resubmission (same subject + same
	// opaque request token) → deduped replay (self-heal: the walk re-runs
	// idempotently; never a second destructive act). A NEW token is a NEW
	// command — re-landed subject data stays erasable.
	rec, entry, rfound := jrn_erasure_record_for(mut j, subject, request)
	if rfound {
		return jrn_erase_replay(mut j, mut msh, rec, entry, subject, mut env)
	}
	// Open every enumerated segment store (predecessors + archives).
	handles, _, disposed := jrn_erase_targets(mut j, msh.enc_key_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: ${err.msg()}')
	}
	defer {
		jrn_erase_close_targets(handles)
	}
	// ── plan: per-store scope (sek + whole-doc set), unioned. ──
	mut docs_union := []string{}
	mut seks := []string{}
	mut per_store_docs := 0
	mut plan_already := 0
	hot_sek, hot_scope := store_erase_plan(mut msh, subject)
	if hot_sek != '' {
		seks << hot_sek
	}
	per_store_docs += hot_scope.len
	for h in hot_scope {
		if h !in docs_union {
			docs_union << h
		}
	}
	for h in handles {
		mut pms, _, pok := store_get_open(h)
		if !pok {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: sealed segment handle unusable during planning')
		}
		psek, pscope := store_erase_plan(mut pms, subject)
		if psek != '' && psek !in seks {
			seks << psek
		}
		per_store_docs += pscope.len
		for hh in pscope {
			if hh !in docs_union {
				docs_union << hh
			}
		}
		for hh in pscope {
			if hh in pms.erased {
				plan_already++
			}
		}
	}
	for hh in hot_scope {
		if hh in msh.erased {
			plan_already++
		}
	}
	docs_union.sort()
	// derived/checkpoint plan counts (the union needles reach cross-store
	// references) + the in-process dedup registry scan (stream-6 records:
	// shred reach beats the retention window; the exempt record is the
	// journaled one, M31).
	mut needles := [subject]
	needles << docs_union
	mut plan_derived := 0
	mut plan_ckpts := 0
	plan_derived += store_erase_computation_victims(mut msh, needles).len
	// cx-platform-store#125: a checkpoint doc whose fetch failed answers the
	// verb (never a shorter plan)
	hot_ckpts, hot_fail := store_erase_checkpoint_victims(mut msh)
	if fe := hot_fail {
		return fe
	}
	plan_ckpts += hot_ckpts.len
	for h in handles {
		mut pms, _, pok := store_get_open(h)
		if pok {
			plan_derived += store_erase_computation_victims(mut pms, needles).len
			seg_ckpts, seg_fail := store_erase_checkpoint_victims(mut pms)
			if fe := seg_fail {
				return fe
			}
			plan_ckpts += seg_ckpts.len
		}
	}
	idem_keys := idem_matching_keys(env, needles)
	// ── the hold RE-CHECK under the commit lock (M30): entries past the pin
	//    re-validate, and the FULL hold set checks against the enumerated doc
	//    scope (hash-scoped holds bind through their covered addresses).
	re_head, re_hold, re_found := jrn_erase_binding_hold(mut j, subject, docs_union) or {
		return mk_err(jrn_err_hold_invalid, 'E_ERASURE_HOLD_INVALID: ${err.msg()}')
	}
	_ = pin_head // the pin's audit value is the recorded holds-head below
	if re_found {
		return jrn_erase_held_err(re_hold, subject)
	}
	generation := jrn_shred_generation_read(j.store_id, j.tenant) + 1
	// head-set scope: the tenant's DATA streams at commit (the reserved cx:*
	// streams are the command's own machinery, not its scope).
	jrn_refresh_head(mut j, '')
	mut head_set := []cx.Node{}
	head_set << cx.mk_element(cx.Element{
		name:  's'
		attrs: [
			cx.Attribute{
				name:  'stream'
				value: cx.sv_of(':default')
			},
			cx.Attribute{
				name:  'head'
				value: cx.sv_of(i64(j.head_seq))
			},
		]
	})
	jrn_named_all(j)
	mut snames := j.named.keys()
	snames.sort()
	for sn in snames {
		if sn.starts_with('cx:') {
			continue
		}
		st := jrn_named_get(j, sn) or { continue }
		head_set << cx.mk_element(cx.Element{
			name:  's'
			attrs: [
				cx.Attribute{
					name:  'stream'
					value: cx.sv_of(sn)
				},
				cx.Attribute{
					name:  'head'
					value: cx.sv_of(i64(st.head_seq))
				},
			]
		})
	}
	report := jrn_shred_report(subject, request, per_store_docs, per_store_docs - plan_already,
		plan_already, seks.len, plan_derived, plan_ckpts, idem_keys.len, 1 + handles.len,
		disposed, generation, re_head)
	// ── the record (the value journaled to the reserved stream). Children,
	//    not reserved root attrs: the record itself must never demand a
	//    nonce + SEK seal.
	mut rec_items := []cx.Node{}
	rec_items << cx.mk_element(cx.Element{
		name:  'subject'
		items: [jrn_str(subject)]
	})
	rec_items << cx.mk_element(cx.Element{
		name:  'request'
		items: [jrn_str(request)]
	})
	for sk in seks {
		rec_items << cx.mk_element(cx.Element{
			name:  'sek'
			items: [jrn_str(sk)]
		})
	}
	rec_items << cx.mk_element(cx.Element{
		name:  'holds-head'
		items: [jrn_int(i64(re_head))]
	})
	rec_items << cx.mk_element(cx.Element{
		name:  'generation'
		items: [jrn_int(i64(generation))]
	})
	rec_items << cx.mk_element(cx.Element{
		name:  'head-set'
		items: head_set
	})
	mut doc_items := []cx.Node{}
	for dh in docs_union {
		doc_items << cx.mk_element(cx.Element{
			name:  'd'
			items: [jrn_str(dh)]
		})
	}
	rec_items << cx.mk_element(cx.Element{
		name:  'docs'
		items: doc_items
	})
	rec_items << cx.mk_element(report)
	record := cx.mk_element(cx.Element{
		name:  'erase-subject'
		items: rec_items
	})
	// ── COMMIT: the record entry + the generation advance land as ONE
	//    durable unit (#614 — the flush-hold scope nests through the append).
	attr_map := cx.mk_element(cx.Element{
		name:  'map'
		items: [
			cx.mk_element(cx.Element{
				name:  'actor'
				items: [jrn_str(actor)]
			}),
			cx.mk_element(cx.Element{
				name:  'authority'
				items: [jrn_str(authority)]
			}),
			cx.mk_element(cx.Element{
				name:  'stream'
				items: [jrn_str(jrn_erase_stream)]
			}),
		]
	})
	store_flush_hold(mut msh)
	appended := jrn_append_privileged([args[0], record, attr_map]) or {
		store_flush_release(mut msh) or {}
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: erase-subject record append failed')
	}
	if is_err_value(appended) {
		store_flush_release(mut msh) or {}
		return appended
	}
	if e := jrn_set_meta_alias(j.store_id, jrn_shred_gen_alias(j.tenant), cx.mk_element(cx.Element{
		name:  'shred-generation'
		attrs: [
			cx.Attribute{
				name:  'value'
				value: cx.sv_of(i64(generation))
			},
		]
	}))
	{
		store_flush_release(mut msh) or {}
		return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: shred-generation advance failed',
			e)
	}
	store_flush_release(mut msh) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: erase-subject durable flush failed: ${err.msg()}')
	}
	// ── POST-COMMIT: the forward-only pivot. The walk executes the recorded
	//    plan; a failure here is LOUD and the committed record self-heals on
	//    the deduped replay. Tombstones carry the entry's own coordinates.
	mut at := ''
	if appended.is_element() {
		at = appended.element().attr('ts')
	}
	jrn_erase_walk_all(mut msh, handles, subject, request, actor, authority, at, needles) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the shred walk failed AFTER the record committed — resubmit erase-subject to self-heal (deduped replay re-runs the idempotent walk): ${err.msg()}')
	}
	idem_drop_keys(mut env, idem_keys)
	return cx.mk_element(report)
}

// jrn_erase_replay answers a resubmission from the committed record: re-run
// the idempotent walk (self-heal — a crashed walk completes here; destroy of
// an absent key and re-erase of a tombstoned doc are no-ops) and return
// `[deduped <the recorded report>]` (stream-6 R13: a PRESENT value carrying
// the original outcome, never the absence channel).
fn jrn_erase_replay(mut j Journal, mut msh MemStore, rec cx.Element, entry cx.Element, subject string, mut env MatchEnv) ?cx.Node {
	request := jrn_erase_child_text(rec, 'request')
	actor := entry.attr('actor')
	authority := entry.attr('authority')
	at := entry.attr('ts')
	mut docs := []string{}
	for it in rec.items {
		if it.is_element() && it.element().name == 'docs' {
			for d in it.element().items {
				if d.is_element() && d.element().name == 'd' && d.element().items.len > 0 {
					v := d.element().items[0]
					if v.is_scalar_node() {
						docs << cx.scalar_value_str_public(v.scalar_node().value)
					} else if v.is_text_node() {
						docs << v.text_node().value
					}
				}
			}
		}
	}
	mut report := cx.Element{
		name: 'shred-report'
	}
	for it in rec.items {
		if it.is_element() && it.element().name == 'shred-report' {
			report = *it.element()
		}
	}
	handles, _, _ := jrn_erase_targets(mut j, msh.enc_key_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: ${err.msg()}')
	}
	defer {
		jrn_erase_close_targets(handles)
	}
	mut needles := [subject]
	needles << docs
	jrn_erase_walk_all(mut msh, handles, subject, request, actor, authority, at, needles) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the self-heal walk failed — resubmit erase-subject: ${err.msg()}')
	}
	keys := idem_matching_keys(env, needles)
	idem_drop_keys(mut env, keys)
	return cx.mk_element(cx.Element{
		name:  'deduped'
		items: [cx.mk_element(report)]
	})
}

// jrn_segment_disposed implements the internal 'journal-segment-disposed'
// builtin: the retention layer records its disposition on the segment index
// (archived-to=<url> after a clone; disposed=true after an archive="none"
// drop) so the index stays TRUTHFUL — the erase walk follows it (§7
// "archived predecessors, archive= stores"). Returns whether a segment row
// matched.
fn jrn_segment_disposed(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: segment-disposed expects (journal, sealed-store-url, disposition)')
	}
	mut j, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	sealed_url := jrn_arg_str(args[1]) or { '' }
	disposition := jrn_arg_str(args[2]) or { '' }
	if sealed_url == '' || disposition == '' {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: segment-disposed needs the sealed store URL and a disposition (`none` or the archive URL)')
	}
	segs := jrn_read_segment_index(j.store_id, j.tenant)
	mut out := []cx.Node{}
	mut touched := false
	for s in segs {
		if s.is_element() && s.element().attr('store') == sealed_url {
			mut attrs := []cx.Attribute{}
			for a in s.element().attrs {
				if a.name == 'disposed' || a.name == 'archived-to' {
					continue
				}
				attrs << a
			}
			if disposition == 'none' {
				attrs << cx.Attribute{
					name:  'disposed'
					value: cx.sv_of(true)
				}
			} else {
				attrs << cx.Attribute{
					name:  'archived-to'
					value: cx.sv_of(disposition)
				}
			}
			out << cx.mk_element(cx.Element{
				name:  'segment'
				attrs: attrs
				items: s.element().items
			})
			touched = true
			continue
		}
		out << s
	}
	if !touched {
		return jrn_bool(false)
	}
	if e := jrn_set_meta_alias(j.store_id, jrn_segments_alias(j.tenant), cx.mk_element(cx.Element{
		name:  'journal-segments'
		items: out
	}))
	{
		return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: segment-index disposition write failed',
			e)
	}
	return jrn_bool(true)
}

// jrn_group_append sends one append to the replication group's leaseholder
// (cx-private#784 S2; distributed_store §5.2): journal-append to the daemon
// the journal was opened on, and, on a `not-leaseholder` refusal, to the
// leader it names, a few times over while an election settles. The answer is
// the entry the single-node append produced on the voters.
fn jrn_group_append(mut j Journal, args []cx.Node) ?cx.Node {
	ms := store_lookup(j.store_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: backing store is gone')
	}
	if ms.remote == unsafe { nil } || ms.remote.xsp == unsafe { nil } {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: a journal opened with group= needs a cx-store(+xsp):// store')
	}
	if j.placed {
		jrn_place_route(mut j, jrn_map_stream(args[2]) or { '' }, false) or {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: ${err.msg()}')
		}
	}
	// the request id: a retry after a lost answer is the same request, and
	// the group applies it once (store_group_serve.v)
	rid := (crand.read(16) or { []u8{len: 16} }).hex()
	owed, carried := jrn_owed_carry(mut j)
	seen := if j.seen.wall != 0 { 'seen="${j.seen.str()}" ' } else { '' }
	mut req := '[journal-append group="${j.group}" tenant="${j.tenant}" rid="${rid}" ${seen}${owed}[event::bytes 0x${sxj_image(args[1])}] [attribution::bytes 0x${sxj_image(args[2])}]'
	if args.len > 3 {
		req += ' [opts::bytes 0x${sxj_image(args[3])}]'
	}
	req += ']'
	mut r := jrn_group_send(mut j, 'journal-append', req)
	// a placed append the routing refuses (§5.4): routed with an older
	// placement, the journal reads it again and sends once more; refused by a
	// leaseholder that decided at an older position than the one read here
	// (its replica has not yet applied the entry routing the aggregate to its
	// group), it sends again while that replica catches up; frozen for its
	// move, it waits for the flip, reads the placement again and sends it to
	// the group it routes to now
	mut rereads := 0
	fdeadline := time.now().add(grp_client_deadline)
	for j.placed && is_err_value(r) && time.now() < fdeadline {
		mut place := j.place
		step := jrn_place_refusal_step(render_canonical(r), place.position(), rereads)
		if step == .give_up {
			break
		}
		if step == .resend {
			time.sleep(20 * time.millisecond)
			r = jrn_group_send(mut j, 'journal-append', req)
			continue
		}
		if step == .await_flip {
			time.sleep(50 * time.millisecond)
		} else {
			rereads++
		}
		was := j.group
		jrn_place_route(mut j, jrn_map_stream(args[2]) or { '' }, true) or {
			jrn_owed_release(carried)
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: ${err.msg()}')
		}
		req = req.replace_once('group="${was}"', 'group="${j.group}"')
		r = jrn_group_send(mut j, 'journal-append', req)
	}
	// a transaction's intent holds the stream (distributed_store.md §5.3):
	// the append waits for its resolution, retrying with the same request id
	deadline := time.now().add(grp_client_deadline)
	mut waits := 0
	for is_err_value(r) && render_canonical(r).contains('CXER5064') && time.now() < deadline {
		waits++
		if waits % 20 == 1 {
			// the holder may be abandoned: push it (store_journal_txn.v)
			mut js := []&Journal{}
			js << &j
			jrn_txn_push(js, &j, r)
		}
		time.sleep(i64(if waits < 10 { 5 } else { 20 }) * time.millisecond)
		r = jrn_group_send(mut j, 'journal-append', req)
	}
	if !(r.is_element() && r.element().name == 'entry') {
		jrn_owed_release(carried)
	}
	if r.is_element() && r.element().name == 'entry' {
		jrn_owed_settle(carried, r)
		// the head-set an `own-writes` read waits for
		e := r.element()
		strm := jrn_entry_attr(e, 'stream')
		seq := jrn_entry_attr(e, 'seq').i64()
		if seq > (j.group_heads[strm] or { 0 }) {
			j.group_heads[strm] = seq
		}
	}
	return r
}

// JrnPlaceStep — what a placed append does after a refusal (§5.4 Routing)
enum JrnPlaceStep {
	give_up    // not a routing refusal, or the placement was read again already
	reread     // routed with an older placement: read it again, send once more
	resend     // the leaseholder decided at an older position than the one read: send again
	await_flip // frozen for its move: wait, read the placement again, send
}

// jrn_place_refusal_step decides a placed append's next step from the
// refusal `msg`, the placement position the journal holds (`read_at`) and
// the number of times it has read the placement again for this append.
// A `CXER5061` refusal names `placement=` the position its leaseholder
// decided at: below `read_at`, that leaseholder's replica has not yet applied
// an entry the journal has read, and it is sent again; at or past it, the
// journal's placement is the older one, read again once.
fn jrn_place_refusal_step(msg string, read_at i64, rereads int) JrnPlaceStep {
	if msg.contains('CXER5066') {
		return .await_flip
	}
	i := msg.last_index('(placement=') or { return .give_up }
	digits := msg[i + 11..].all_before(')')
	if digits.len > 0 && digits.bytes().all(it >= `0` && it <= `9`) && digits.i64() < read_at {
		return .resend
	}
	return if rereads == 0 { .reread } else { .give_up }
}

// jrn_group_send sends one request to the replication group's leaseholder
// (an append, a transaction's verb): to the daemon the journal was opened
// on, and, on a `not-leaseholder` refusal, to the leader it names, a few
// times over while an election settles; the answer, or the refusal it ends
// on.
fn jrn_group_send(mut j Journal, verb string, req string) cx.Node {
	return jrn_group_send_on(mut j, verb, req, false)
}

// jrn_group_send_on is jrn_group_send; `own` sends through a session of its
// own beside each one it would use (jrn_group_own): an owed resolution sent
// on its own (distributed_store.md §5.3 What the coordinator owes)
fn jrn_group_send_on(mut j Journal, verb string, req string, own bool) cx.Node {
	ms := store_lookup(j.store_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: backing store is gone')
	}
	if ms.remote == unsafe { nil } || ms.remote.xsp == unsafe { nil } {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: a journal opened with group= needs a cx-store(+xsp):// store')
	}
	mut rb := if j.group_lead != '' { jrn_group_session(mut j, ms.remote, j.group_lead) } else { ms.remote }
	// a failover is found fast (#784 M3: a new leaseholder takes writes within
	// 1 s of the fault): a refusal naming the leader is followed at once; one
	// naming none, or an unreachable voter, moves to the next voter; the wait
	// between tries starts at 10 ms, grows to 50 ms, and only after a whole
	// round of the voters
	deadline := time.now().add(grp_client_deadline)
	mut misses := 0
	// voters this append found unreachable, and when: a follower goes on
	// naming a leader that died until its election timeout runs out, and a
	// hint naming one just found down is taken as no hint for a while
	mut down := map[string]i64{}
	mut selfs := 0
	mut strangers := 0
	// what each try got, named in the refusal (cx-private#2060)
	mut tries := JrnGroupTries{
		start: time.now()
	}
	for attempt := 0; time.now() < deadline; attempt++ {
		t0 := time.now()
		r, okx := xcl_exchange_ticks(if own { jrn_group_own(rb) } else { rb }, verb, req,
			jrn_group_try_ticks(verb, deadline - time.now()))
		tries.note(rb.xsp.endpoint, time.since(t0), okx, r)
		if okx && is_err_value(r) {
			msg := render_canonical(r)
			if msg.contains('CXER5061') && msg.contains('no replication group')
				&& strangers < j.group_voters.len {
				// a daemon outside the group (the one the journal was opened
				// on, when the placement routes to a group it holds no
				// replica of, §5.4): its voters in turn
				strangers++
				rb = jrn_group_next(mut j, ms.remote, rb)
				continue
			}
			if msg.contains('CXER5060') {
				lead := msg.all_after('leader=').all_before('"').all_before(' ').all_before("'")
				if lead != '' && lead != 'none' {
					nb := jrn_group_by_did(mut j, ms.remote, msg) or {
						jrn_group_session(mut j, ms.remote, lead)
					}
					if nb.xsp.endpoint != rb.xsp.endpoint
						&& time.now().unix_milli() - (down[nb.xsp.endpoint] or { 0 }) > grp_client_down_ms {
						rb = nb
						continue
					}
					if nb.xsp.endpoint == rb.xsp.endpoint && selfs < 20 {
						// the leader itself, its lease not yet held (a new
						// leader holds it after one heartbeat round): it
						// is the one to ask again, shortly
						selfs++
						time.sleep(5 * time.millisecond)
						continue
					}
				}
				rb = jrn_group_next_up(mut j, ms.remote, rb, down)
				misses++
				time.sleep(jrn_group_backoff(misses, j.group_voters.len))
				continue
			}
		}
		if !okx {
			// unreachable: the next voter the journal was given
			j.group_lead = ''
			down[rb.xsp.endpoint] = time.now().unix_milli()
			rb = jrn_group_next_up(mut j, ms.remote, rb, down)
			misses++
			time.sleep(jrn_group_backoff(misses, j.group_voters.len))
			continue
		}
		if !is_err_value(r) {
			j.group_lead = '${if rb.xsp.tls { 'xsps' } else { 'xsp' }}://${rb.host}:${rb.port}'
		}
		return r
	}
	return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: group ${j.group}: no leaseholder took the ${verb} (${tries.text()})')
}

// JrnGroupTries — what each try of a group request got (jrn_group_send_on),
// named when no leaseholder took it: how many tries over how long, the
// not-leaseholder refusals and the leader the last one named, the
// unreachable tries and the last fault, the daemons outside the group, and
// the longest try (cx-private#2060: a refusal that said only 'no leaseholder
// took' could not tell a lease that lapsed from an answer that never came)
struct JrnGroupTries {
	start time.Time
mut:
	n           int
	refused     int
	last_lead   string
	unreachable int
	last_fault  string
	strangers   int
	other       int
	longest     time.Duration
	longest_at  string
}

fn (mut t JrnGroupTries) note(endpoint string, took time.Duration, ok bool, r cx.Node) {
	t.n++
	if took > t.longest {
		t.longest = took
		t.longest_at = endpoint
	}
	if !ok {
		t.unreachable++
		t.last_fault = render_canonical(r).all_after('E_STORE_BACKEND_UNREACHABLE: ').all_before('"').all_before("'")
		return
	}
	if !is_err_value(r) {
		return
	}
	msg := render_canonical(r)
	if msg.contains('CXER5060') {
		t.refused++
		t.last_lead = msg.all_after('leader=').all_before('"').all_before(' ').all_before("'")
	} else if msg.contains('CXER5061') && msg.contains('no replication group') {
		t.strangers++
	} else {
		t.other++
	}
}

fn (t JrnGroupTries) text() string {
	mut parts := ['${t.n} tries in ${time.since(t.start).milliseconds()} ms']
	if t.refused > 0 {
		parts << '${t.refused} not-leaseholder (the last naming ${if t.last_lead == '' {
			'none'
		} else {
			t.last_lead
		}})'
	}
	if t.unreachable > 0 {
		parts << '${t.unreachable} unreachable (the last: ${t.last_fault})'
	}
	if t.strangers > 0 {
		parts << '${t.strangers} outside the group'
	}
	if t.other > 0 {
		parts << '${t.other} other'
	}
	if t.n > 0 {
		parts << 'the longest ${t.longest.milliseconds()} ms at ${t.longest_at}'
	}
	return parts.join('; ')
}

// jrn_place_route points handle `j` at the group the placement routes
// (tenant, stream) to (distributed_store.md §5.4): its voters and its last
// known leaseholder. The placement is read from the placement group when
// the handle has none yet, when `fresh`, or when it routes the aggregate
// nowhere.
fn jrn_place_route(mut j Journal, stream string, fresh bool) ! {
	mut place := j.place
	if fresh || place.position() == 0 || place.group_for(j.tenant, stream) == '' {
		jrn_place_load(mut j)!
	}
	g := place.group_for(j.tenant, stream)
	if g == '' {
		return error('the placement routes aggregate `${stream}` of tenant ${j.tenant} to no group')
	}
	if g != j.group {
		j.group_leads[j.group] = j.group_lead
		j.group = g
		j.group_lead = j.group_leads[g] or { '' }
		vs := place.group_voters(g)
		j.group_voters = if vs.len > 0 { vs } else { j.place_voters.clone() }
	}
}

// jrn_place_load reads the placement journal's entries past the handle's
// position, at the placement group's leaseholder
fn jrn_place_load(mut j Journal) ! {
	if !j.place_open {
		// the placement journal on this handle's own store (its session and
		// identity), read at the placement group's leaseholder
		ms := store_lookup(j.store_id) or { return error('backing store is gone') }
		h := jrn_attach([store_handle_element(j.store_id, ms), store_str(grp_placement_tenant),
			cx.mk_map([cx.mk_entry('create', cx.mk_string('false'))])]) or {
			return error('cannot attach the placement journal')
		}
		if is_err_value(h) {
			return error('cannot attach the placement journal: ${render_canonical(h)}')
		}
		mut pj, _, ok := jrn_get_open(h)
		if !ok {
			return error('cannot attach the placement journal')
		}
		pj.group = grp_placement_group
		pj.group_voters = j.place_voters.clone()
		pj.group_read = 'linearizable'
		j.place_h = h
		j.place_open = true
	}
	mut place := j.place
	grp_placement_fold_journal(mut place, j.place_h)
}

// how long a group append or read keeps looking for the leaseholder
const grp_client_deadline = 15 * time.second

// a try of a journal-append waits this many 1 s ticks for its answer: the leaseholder
// answers within grp_append_timeout (5 s) whatever the entry's fate, so 7 s is a live
// answer's bound plus slack, and two tries fit in grp_client_deadline (cx-private#2060)
const grp_append_try_ticks = 7

// jrn_group_try_ticks — the 1 s ticks one try of a group request waits for its answer
// (cx-private#2060). A journal-append's try waits grp_append_try_ticks and never past the
// deadline's `left`: an answer lost on its way (box-p-p2m2i: the leaseholder's answering
// thread never returned) costs one try, and the retry carries the same request id, which
// the group applies once (store_group_serve.v rid window). Other verbs keep the
// transport's unary budget (no request id makes their retry safe).
fn jrn_group_try_ticks(verb string, left time.Duration) int {
	if verb != 'journal-append' {
		return xcl_reply_ticks
	}
	mut t := int((i64(left) + i64(time.second) - 1) / i64(time.second))
	if t > grp_append_try_ticks {
		t = grp_append_try_ticks
	}
	if t < 1 {
		t = 1
	}
	return t
}

// how long a voter an append found unreachable is not followed on a hint
const grp_client_down_ms = 1000

// jrn_group_next_up — jrn_group_next, past the voters this append found
// unreachable within grp_client_down_ms (`rb`'s successor when all were)
fn jrn_group_next_up(mut j Journal, base &RemoteBackend, rb &RemoteBackend, down map[string]i64) &RemoteBackend {
	first := jrn_group_next(mut j, base, rb)
	mut nb := first
	now := time.now().unix_milli()
	for _ in 0 .. j.group_voters.len {
		if now - (down[nb.xsp.endpoint] or { 0 }) > grp_client_down_ms {
			return nb
		}
		nb = jrn_group_next(mut j, base, nb)
	}
	return first
}

// jrn_group_by_did — the session this client already holds to the voter a
// refusal names by its DID (`leader-did=`), whatever URL it was dialed at:
// the journal's own, a voter's from group-voters, or one an earlier refusal
// named. The URL a voter knows its peers by need not be the one a client
// reaches it at, so a session is matched by the DID its responder proved,
// and reused rather than a new one dialed (distributed_store.md §5.2
// Writing). none when no held session has proved that DID.
fn jrn_group_by_did(mut j Journal, base &RemoteBackend, msg string) ?&RemoteBackend {
	did := msg.all_after('leader-did=').all_before('"').all_before(' ').all_before("'")
	if !msg.contains('leader-did=') || did == '' {
		return none
	}
	if base.xsp != unsafe { nil } && base.xsp.peer_did == did {
		return base
	}
	for _, rb in j.group_peers {
		if rb.xsp != unsafe { nil } && rb.xsp.peer_did == did {
			return rb
		}
	}
	return none
}

// jrn_group_next — the session to the voter after `rb` in the journal's
// group-voters (the first when `rb` is none of them); `rb` when none are given
fn jrn_group_next(mut j Journal, base &RemoteBackend, rb &RemoteBackend) &RemoteBackend {
	n := j.group_voters.len
	if n == 0 {
		return rb
	}
	mut at := -1
	for i, u in j.group_voters {
		if jrn_group_session(mut j, base, u).xsp.endpoint == rb.xsp.endpoint {
			at = i
			break
		}
	}
	return jrn_group_session(mut j, base, j.group_voters[(at + 1) % n])
}

// jrn_group_backoff — the wait after the `misses`-th refused or unreachable
// try: none within the first round of the voters, then 10 ms doubling to 50 ms
fn jrn_group_backoff(misses int, voters int) time.Duration {
	if misses < voters {
		return 0
	}
	k := misses - voters
	ms := if k >= 3 { 50 } else { 10 << k }
	return time.Duration(i64(if ms > 50 { 50 } else { ms }) * time.millisecond)
}

// jrn_group_of — the open replicated journal `args[0]` names, if it is one
fn jrn_group_of(args []cx.Node) ?&Journal {
	if args.len == 0 {
		return none
	}
	j, _, ok := jrn_get_open(args[0])
	if !ok || j.group == '' {
		return none
	}
	return j
}

// jrn_group_read serves journal-read / -since / -slice on a replicated
// journal over the store wire (distributed_store §5.2 Reads), by the handle's
// `group-read`: the replica profile at the daemon it is on; `linearizable`
// at the leaseholder, after its read barrier (a `not-leaseholder` refusal is
// followed to the leader it names); `own-writes` at any voter, once it has
// applied this handle's acknowledged appends (`not-caught-up` is followed to
// the leader). The answers are the single-node read's: an [entry] or
// absence, a sequence of entries.
fn jrn_group_read(mut j Journal, name string, args []cx.Node) ?cx.Node {
	return jrn_group_read_at(mut j, name, args, map[string]i64{})
}

// jrn_group_head answers head / head-fresh on a replicated journal
// (cx-platform-store#149): `local` is the single-node answer, the head alias
// of the daemon the handle is opened on as it stands, which a voter that has
// not applied this handle's acknowledged appends answers below them. Under
// `linearizable` the head is the leaseholder's, after its read barrier (its
// entries past `local`); under `replica` and `own-writes` it is never below
// the handle's own acknowledged append to the stream (group_heads, and the
// `group-at` head-set): that entry is read at the head-set of that one stream.
fn jrn_group_head(mut j Journal, args []cx.Node, local cx.Node) cx.Node {
	if is_err_value(local) {
		return local
	}
	stream := jrn_opt_stream(args, 1)
	key := if jrn_is_default(stream) { '' } else { stream }
	mut have := i64(0)
	if local.is_element() && local.element().name == 'entry' {
		have = jrn_entry_attr(local.element(), 'seq').i64()
	}
	if j.group_read == 'linearizable' {
		mut sargs := [args[0], jrn_int(have + 1)]
		if args.len > 1 {
			sargs << args[1]
		}
		r := jrn_group_read(mut j, 'journal-since', sargs) or { return local }
		if is_err_value(r) {
			return r
		}
		if r.is_element() {
			for k := r.element().items.len - 1; k >= 0; k-- {
				e := r.element().items[k]
				if e.is_element() && e.element().name == 'entry' {
					return e
				}
			}
		}
		return local
	}
	mut own := j.group_heads[key] or { i64(0) }
	if (j.group_at[key] or { i64(0) }) > own {
		own = j.group_at[key] or { i64(0) }
	}
	if own <= have {
		return local
	}
	mut rargs := [args[0], jrn_int(own)]
	if args.len > 1 {
		rargs << args[1]
	}
	mut at := map[string]i64{}
	at[key] = own
	r := jrn_group_read_at(mut j, 'journal-read', rargs, at) or { return local }
	if is_err_value(r) || (r.is_element() && r.element().name == 'entry') {
		return r
	}
	return local
}

// jrn_group_read_at is jrn_group_read with `own`, a head-set of the handle's
// own the read waits at whatever its profile (except linearizable, which the
// leaseholder serves): jrn_group_head's read of its own acknowledged append.
fn jrn_group_read_at(mut j Journal, name string, args []cx.Node, own map[string]i64) ?cx.Node {
	// this handle's own committed transactions are visible to its reads: the
	// resolutions it owes the group land first (§5.3)
	jrn_owed_wait(mut j)
	ms := store_lookup(j.store_id) or {
		return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: backing store is gone')
	}
	if ms.remote == unsafe { nil } || ms.remote.xsp == unsafe { nil } {
		return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: a journal opened with group= needs a cx-store(+xsp):// store')
	}
	if j.placed {
		ridx := if name in ['journal-read', 'journal-since'] { 2 } else { 3 }
		jrn_place_route(mut j, jrn_opt_stream(args, ridx), false) or {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: ${err.msg()}')
		}
	}
	mut attrs := 'group="${j.group}" tenant="${j.tenant}"'
	mut sidx := 2
	match name {
		'journal-read' {
			seq := jrn_arg_int(if args.len > 1 { args[1] } else { cx.mk_empty_map() }) or {
				return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: read expects an integer seq')
			}
			attrs += ' seq=${seq}'
		}
		'journal-since' {
			from := jrn_arg_int(if args.len > 1 { args[1] } else { cx.mk_empty_map() }) or {
				return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: since from')
			}
			attrs += ' from=${from}'
		}
		else {
			from := jrn_arg_int(if args.len > 1 { args[1] } else { cx.mk_empty_map() }) or {
				return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: slice expects (journal, from, to)')
			}
			to := jrn_arg_int(if args.len > 2 { args[2] } else { cx.mk_empty_map() }) or {
				return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: slice expects (journal, from, to)')
			}
			attrs += ' from=${from} to=${to}'
			sidx = 3
		}
	}
	stream := jrn_opt_stream(args, sidx)
	if !jrn_is_default(stream) {
		attrs += ' stream="${stream}"'
	}
	// a waiting read (journal.md §3.3 `since … {wait-ms:}`): served at the
	// head-set (stream, from) by whichever voter the handle reaches, after
	// that voter's bounded wait for it (distributed_store.md §5.2 reads at a
	// head-set); a leader that has not applied it by then answers empty
	wait_ms := jrn_since_wait_ms(name, args) or { return mk_err(jrn_err_arg_invalid, err.msg()) }
	mut body := ''
	if wait_ms > 0 {
		from := jrn_arg_int(args[1]) or { 0 }
		mut heads := j.group_at.clone()
		for k, v in j.group_heads {
			if v > (heads[k] or { 0 }) {
				heads[k] = v
			}
		}
		key := if jrn_is_default(stream) { '' } else { stream }
		if from > (heads[key] or { 0 }) {
			heads[key] = from
		}
		body = ' [at'
		for k, v in heads {
			body += ' [head stream="${k}" seq=${v}]'
		}
		body += ']'
		attrs += ' wait-ms=${wait_ms}'
	} else if j.group_read == 'linearizable' {
		attrs += ' read="linearizable"'
	} else if own.len > 0 {
		body = ' [at'
		for k, v in own {
			body += ' [head stream="${k}" seq=${v}]'
		}
		body += ']'
	} else if j.group_read == 'own-writes' {
		mut heads := j.group_at.clone()
		for k, v in j.group_heads {
			if v > (heads[k] or { 0 }) {
				heads[k] = v
			}
		}
		if heads.len > 0 {
			body = ' [at'
			for k, v in heads {
				body += ' [head stream="${k}" seq=${v}]'
			}
			body += ']'
			if j.group_wait_ms != '' {
				attrs += ' wait-ms=${j.group_wait_ms}'
			}
		}
	}
	req := '[${name} ${attrs}${body}]'
	mut rb := if j.group_read == 'linearizable' && j.group_lead != '' && wait_ms == 0 {
		jrn_group_session(mut j, ms.remote, j.group_lead)
	} else {
		ms.remote
	}
	mut asked := rb.xsp.endpoint
	mut strangers := 0
	pdeadline := time.now().add(grp_client_deadline)
	mut pushes := 0
	// the last transport fault, named when no voter serves the read
	// (cx-private#2061: a refused grant read as a cluster fault)
	mut last_fault := ''
	for attempt := 0; attempt < 20; attempt++ {
		mut r := cx.mk_empty_map()
		mut events := []cx.Element{}
		mut okx := false
		if name == 'journal-read' {
			r, okx = xcl_exchange(rb, name, req)
		} else {
			events, r, okx = xcl_stream(rb, name, req)
			if okx && !xcl_is_err(r) {
				r = cx.mk_empty_map()
			}
		}
		if okx && is_err_value(r) {
			msg := render_canonical(r)
			if msg.contains('CXER5061') && msg.contains('no replication group')
				&& strangers < j.group_voters.len {
				// a daemon outside the group: its voters in turn (§5.4)
				rb = jrn_group_session(mut j, ms.remote, j.group_voters[strangers])
				asked = rb.xsp.endpoint
				strangers++
				continue
			}
			if msg.contains('CXER5064') && msg.contains('reason=push') && time.now() < pdeadline {
				// a transaction's intent holds the stream (§5.3 Reads that
				// meet an intent): push the holder, wait it out, read again
				pushes++
				if pushes % 20 == 1 {
					mut js := []&Journal{}
					js << &j
					jrn_txn_push(js, &j, r)
				}
				time.sleep(i64(if pushes < 10 { 2 } else { 20 }) * time.millisecond)
				attempt--
				continue
			}
			if msg.contains('CXER5060') || msg.contains('CXER5062') {
				lead := msg.all_after('leader=').all_before('"').all_before(' ').all_before("'")
				if msg.contains('CXER5062') && (lead == 'none'
					|| jrn_group_session(mut j, ms.remote, lead).xsp.endpoint == asked) {
					// the leader itself has not applied the head-set: a
					// waiting read found nothing new within its wait
					if wait_ms > 0 {
						return jrn_empty()
					}
					return r
				}
				if lead != '' && lead != 'none' {
					rb = jrn_group_session(mut j, ms.remote, lead)
					asked = rb.xsp.endpoint
					if attempt == 0 {
						continue
					}
				}
				time.sleep(i64(50 + 50 * attempt) * time.millisecond)
				continue
			}
			return r
		}
		if !okx {
			if is_err_value(r) {
				last_fault = '${asked}: ${render_canonical(r).limit(300)}'
			}
			if j.group_voters.len > 0 {
				rb = jrn_group_session(mut j, ms.remote, j.group_voters[attempt % j.group_voters.len])
				asked = rb.xsp.endpoint
			}
			time.sleep(i64(50 + 50 * attempt) * time.millisecond)
			continue
		}
		if name == 'journal-read' {
			if !r.is_element() || r.element().attr('present') != 'true' {
				return jrn_empty()
			}
			b := sx_bytes_child(r.element(), 'body') or { return jrn_empty() }
			doc := cx.bin_to_doc(b) or { return jrn_empty() }
			if doc.elements.len == 0 {
				return jrn_empty()
			}
			return doc.elements[0]
		}
		mut items := []cx.Node{}
		for ev in events {
			b := sx_bytes_child(ev, 'body') or { continue }
			doc := cx.bin_to_doc(b) or { continue }
			if doc.elements.len > 0 {
				items << doc.elements[0]
			}
		}
		if items.len == 0 {
			return jrn_empty()
		}
		return jrn_seq(items)
	}
	last := if last_fault != '' { ' (last: ${last_fault})' } else { '' }
	return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: group ${j.group}: no voter served the read${last}')
}

// jrn_group_session — the handle's session to the voter at `url`: the one
// the journal was opened on when it is that voter, else one kept per URL.
fn jrn_group_session(mut j Journal, base &RemoteBackend, url string) &RemoteBackend {
	a := url.replace('xsps://', '').replace('xsp://', '')
	if a == '${base.host}:${base.port}' {
		return base
	}
	if p := j.group_peers[url] {
		return p
	}
	p := jrn_group_peer(base, url)
	j.group_peers[url] = p
	return p
}

// jrn_group_own — the session an owed resolution sent on its own goes
// through instead of `rb` (distributed_store.md §5.3 What the coordinator
// owes): to the same voter, as the same identity, one per session it stands
// beside, held for the process. A session runs one exchange at a time, so a
// resolution sent on the caller's session held the next transaction's
// intents until it was answered, and the leaseholder stamped them that much
// later, above the staging timestamp.
fn jrn_group_own(rb &RemoteBackend) &RemoteBackend {
	if rb.xsp == unsafe { nil } {
		return rb
	}
	key := '${u64(voidptr(rb.xsp)).hex()} ${rb.xsp.endpoint}'
	mut l := unsafe { g_jrn_txn_lock }
	l.@lock()
	defer {
		l.unlock()
	}
	mut reg := jrn_txn_reg()
	if s := reg.own[key] {
		return s
	}
	s := jrn_group_peer(rb, '${if rb.xsp.tls { 'xsps' } else { 'xsp' }}://${rb.xsp.host}:${rb.xsp.port}')
	reg.own[key] = s
	return s
}

// jrn_group_own_drop — cx-platform-store#152: the owed-resolution session
// jrn_group_own keeps beside `rb` goes with `rb`'s handle
fn jrn_group_own_drop(rb &RemoteBackend) {
	if rb == unsafe { nil } || rb.xsp == unsafe { nil } {
		return
	}
	key := '${u64(voidptr(rb.xsp)).hex()} ${rb.xsp.endpoint}'
	mut l := unsafe { g_jrn_txn_lock }
	l.@lock()
	mut reg := jrn_txn_reg()
	s := reg.own[key] or {
		l.unlock()
		return
	}
	reg.own.delete(key)
	l.unlock()
	xcl_hangup(s)
}

// jrn_group_peer — a session like `base`'s (same identity and mount) to the
// voter at `url` (xsp://host:port).
fn jrn_group_peer(base &RemoteBackend, url string) &RemoteBackend {
	a := url.replace('xsps://', '').replace('xsp://', '')
	host := a.all_before_last(':')
	port := a.all_after_last(':').int()
	tls := url.starts_with('xsps://')
	return &RemoteBackend{
		scheme: base.scheme
		host:   host
		port:   port
		dir:    base.dir
		xsp:    &XspClientSession{
			mu:       sync.new_mutex()
			tls:      tls
			host:     host
			port:     port
			tenant:   base.xsp.tenant
			endpoint: '${if tls { 'tls' } else { 'tcp' }}://${host}:${port}'
			did:      base.xsp.did
			seed:     base.xsp.seed
		}
	}
}

