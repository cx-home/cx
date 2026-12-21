@[has_globals]
module store
import code {
	Closure,
	Item,
	MatchEnv,
	PredicateEvalContext,
	Value,
	cap_guard,
	cap_thread_id,
	caps_path_guard,
	did_key_bytes,
	err_boundary_refusal,
	err_diagnostic,
	errs_permitted_node,
	eval_predicate_filter,
	find_err_at_rest,
	http_attr,
	invoke_closure,
	is_err_value,
	mk_err,
	render_canonical,
	resolve_closure,
	crypto_ct_equal,
	cst_atom
cst_refusal
cst_read_declared
cst_check_floor,
}

import cx
import cxstore
import io
import os
import sync
import sync.stdatomic
import time
import encoding.hex
import crypto.ed25519
import crypto.sha256

// errno/ESRCH for the stale-tmp sweep's kill(pid, 0) liveness probe (#292);
// C.kill itself is declared in stdlib_process.v (same module).
#include <errno.h>

// flock(2) + LOCK_EX/LOCK_NB/LOCK_UN for the #1005 cross-process
// writable-open guard (store_root_lock). ftruncate(2) re-stamps the holder
// record in place once the lock is ours.
#include <sys/file.h>

fn C.flock(fd int, operation int) int

// fcntl(2) F_SETFD/FD_CLOEXEC: the sentinel's descriptor is never inherited.
#include <fcntl.h>

fn C.ftruncate(fd int, length i64) int

// stdlib_store.v — native primitives + mem:// backend for the
// `cx-platform/store` content-addressed object store (spec/03-approved/platform/store.md).
//
// The module's `[?def]` bodies (stdlib_src_store, below) forward to the
// native primitives here, dispatched via stdlib_dispatch.v::stdlib_builtin.
// Storage state cannot be expressed in pure CX (a Store is mutated
// in-place across calls; CX values are immutable), so each open Store is
// a heap MemStore registered in a process-global registry and referenced
// by an integer handle carried on the returned `[store handle=N …]`
// element.
//
// BACKEND COVERAGE: `mem://` and `file://` are functional.
// `mem://` is the Memory tier (§2.2.1) — pure in-process, no filesystem
// and no network — so per §9 it requires NO host capability (D-STORE-1).
// `file://` is the LocalFiles tier (§2.2.1): it persists the same in-process
// store model to a directory and is capability-gated (`write` for a
// read-write open, `read` for a read-only open) — denied at `open` with
// CXER0271 when ungranted (deny-by-default, security.md §4). On open it
// loads the directory's index (if any); each mutation is written through to
// the index file, so docs/aliases survive across opens of the same path.
// The current on-disk form is a single length-prefixed `.cxstore-index`
// file; the §4.1 sharded/zstd layout is a future on-disk refinement
// (the API contract + content-addressed identity are unaffected). The
// remote/service backends (network I/O) remain deferred to the integration
// suite and are denied at open without a `net` grant.
//
// Doc identity = SHA-256 of the doc's strict canonical bytes (§2.1,
// spec/core/canonical.md §1.2), computed via the Layer-1 text-hash
// surface cx.cx_text_hash over render_canonical(doc) — identical to the
// `cx hash` CLI and cross-binding parity hashes.

// ── mem:// backend state ─────────────────────────────────────────────

// ColWarm is what `col-warm=true`'s visit at the open read and kept (store.md §6.6a,
// cx-platform-store#108; store_col_warm_apply): the documents decoded, the full column lists
// kept, their bytes, and the visit's wall time.
struct ColWarm {
mut:
	ran       bool
	documents int
	tables    int
	bytes     i64
	ms        i64
}

// MemStore is the in-process state for one open `mem://` Store handle.
// `docs` maps a doc hash (lowercase hex) → the doc's strict canonical
// text; `doc_order` / `alias_order` preserve insertion order for stable
// list / iter enumeration.
@[heap]
struct MemStore {
mut:
	// cx-platform-store#185: each replication group's deleted set on this voter, loaded once
	// (store_group_delete.v GrpDelSet; its chunks are voter-local cx-group/ aliases)
	grp_del map[string]&GrpDelSet
	// distributed_store.md §5.5 (cx-platform-store#45): a store opened with
	// {placement: true} over groups — its placed journal handle, the tenant,
	// and the newest stamp the handle has seen (store_group_docs.v)
	placed      bool
	placed_h    cx.Node
	placed_seen GrpHlc
	// cx-platform-store#182: the data group that serves this store ('' for none), set by
	// store_group_serve_start — a removal that would act on this node's store alone (SQL
	// DELETE / UPDATE, the profile / gRPC delete) is refused here (store_group_delete.v)
	group_served string
	url         string
	// the resource jrn_store_alias_local names to cap_guard, made once at open: built on each
	// call it was two allocations an append (cx-platform-store#213); '' is built there
	alias_res   string
	backend     string
	encoding    string
	compression string
	read_only   bool
	is_open     bool
	// cx-platform-store#154 P19b: the last handle's registry ids, kept while
	// its close runs (store-close retires the handle first; the close's run
	// seal reads the store's directories by these ids: jrun_store_ids)
	closing_ids []int
	// cx-platform-store#154 (clause B): the close seal's commit is running. Its
	// flush skips step 6's compaction and refs checkpoint (store_cxpack_flush_at):
	// both rewrite O(the store) in memory, and outside an append's flush
	// (bg_ckpt) a log holding superseded refs records compacts inline — a
	// 768,000-record journal's close peaked at 88 MB against 26 MB without it
	close_sealing bool
	// model is the storage model for object-graph backends (spec §4.6, an open-time
	// property): '' / 'subtree' = decompose into the content-addressed Merkle graph
	// (default); 'document' = the degenerate one-object-per-doc form (store the whole
	// canonical blob as a single object, "don't decompose"). Both satisfy the same
	// Layer-1 API; the model is invisible to it. Set from the `model=` open-opt;
	// must be re-specified on reopen until self-describing reopen lands (Phase 5).
	model string
	// root is the filesystem directory for the `file://` backend (the path
	// component of the open URL); empty for the in-process `mem://` backend.
	root        string
	docs        map[string]string
	doc_order   []string
	// blob_kind marks keys stored under the OPAQUE identity rule (F1', ruled
	// 2026-08-08): identity = hash of the RAW bytes; byte-exact round-trip; no
	// canonicalization ever. Structured docs (canonical-bytes identity) never
	// appear here. Persisted as the 'B' record kind; every blob READ re-verifies
	// key == hash(raw) at the boundary (store_get_blob_local).
	blob_kind   map[string]bool
	aliases     map[string]string
	alias_order []string
	// cx-platform-store#15: the COLD tier of the refs (a cxpack store opened
	// from a CXREFS03 checkpoint, read in place — store_refs_cold.v) and the
	// cold entries removed since it; every refs access goes through
	// store_refs.v, which composes it with the maps above (the HOT tier).
	cold                  &ColdStack = unsafe { nil }
	// what a journal's first touch read of `cold` off the op-lock
	// (store_cold_memo_put, cx-private#2037 W2); under the op-lock
	cold_memo &ColdMemo = unsafe { nil }
	cold_dead             map[string]bool
	cold_dead_dirty       []string
	cold_alias_dead       map[string]bool
	cold_alias_dead_dirty []string
	// op_lock serializes access to this store's mutable state. A Store handle
	// is single-owner; `[par]` over one shared handle used to race the docs/
	// aliases maps and crash the process (#74 Defect 2). Each op claims the
	// lock with a non-blocking try_lock; a contending thread gets a clean
	// E_STORE_HANDLE_RACE value instead of a segfault. Lazily allocated at
	// open (a nil lock = legacy/unopened handle → guard is skipped).
	op_lock &sync.Mutex = unsafe { nil }
	// #628: WRITABLE opens of one canonical root SHARE this MemStore (two
	// independent writers on one root used to collide on segment numbering —
	// the second flush clobbered the first's segment file). open_count
	// refcounts the live handles; close retires the store only at zero.
	// lock_owner/lock_depth make op-lock acquisition REENTRANT per thread
	// (store_lock_enter/exit): a verb's guard, the jrn layer's flush scope,
	// and the mutation funnels nest on one mutex instead of deadlocking.
	// Ops on a shared store BLOCK on contention (two legitimate owners);
	// the single-handle try-lock refusal contract is unchanged.
	open_count int = 1
	lock_owner u64
	lock_depth int
	lock_t0    u64 // P7X: when the outermost take of the write lock was made
	// cx-platform-store#67: the op lock hands off — lock_waiters counts the threads
	// blocked in store_lock_enter, lock_last the thread that released it last
	// (both atomic): a thread re-taking the lock while another waits lets that one
	// in first (store_lock_enter)
	lock_waiters u64
	lock_last    u64
	lock_rel     u64 // P7X LOCKTIME (CX_COLD_STATS): when the write lock was last let go
	wl_mark      u64     // P7X LOCKTIME: the append hold's last step mark (wl_step 6 at the exit)
	ap_t         u64     // P27X READ (CX_COLD_STATS): the stepped take's last mark (ap_mark)
	ap_take      int     // P27X READ: which of the appender's takes is stepped (0 none)
	gs_on        bool    // P24X READ (CX_COLD_STATS): the group-commit leader's take is being stepped
	// cx-private#2037 P24X (CX_2037_LEADIO): work queued under the store lock
	// that runs after it is let go (store_post_unlock): an adopt's closes and
	// sweeps
	post_unlock []fn ()
	gs_in_ns     u64     // P24X READ: the time store_cxpack_flush_at took inside the leader's take
	lock_ra0     voidptr // P7X LOCKTIME: the outermost take's caller and its caller
	lock_ra1     voidptr
	// cx-private#2037: the lock the op-lock's takers hold — a JrnLock, made
	// at the first take of a store that has an `op_lock` (store_op_jl): the
	// thread that takes it wakes one waiter, which is awake and trying when it
	// is released, so a hand-over costs no wake-up
	op_jl &JrnLock = unsafe { nil }
	// #1005: the cross-process writable-open guard's sentinel path, when this
	// store took it (a WRITABLE open of a substrate with a local root). Empty
	// for a read-only open — exempt by the one-writer + N-read-only-readers
	// discipline — and for a store with no local root (mem://,
	// columnar-over-s3). store-close releases it when the LAST handle on this
	// store goes; every open-time error path after the take releases it too.
	lock_key string
	// declared_consistency is the stream-7 handle floor (L123,
	// consistency_vocabulary.md): the `consistency` open-opts tokens,
	// validated ONCE at declaration against store_guarantee_advert. Empty =
	// undeclared (pre-vocabulary behavior, byte-identical). A declared
	// `:linearizable-ref` makes expect-less ref writes (set-alias /
	// delete-alias) and `branch-force` REFUSE on this handle (F5).
	declared_consistency []string
	// replica_role marks a REPLICA surface (stream 9, audit M8 — the
	// replica declaration profile): its guarantee advert is the replica
	// set, so :read-your-writes / :linearizable-ref declarations refuse
	// at wiring time (offline ref advance is where conflict values land).
	replica_role bool
	// log_records counts records currently in the on-disk append log (#74
	// Defect 1). file:// mutations APPEND one record instead of rewriting the
	// whole index (O(n) per op → O(n^2) total); when the log accumulates enough
	// redundancy vs live state it is compacted back to a snapshot. mem:// unused.
	log_records int
	// compactions counts the whole-pack rewrites (store_cxpack_compact) this
	// handle has run (store.md §10.1: on a group-commit leader only the
	// segment backstop and `gc` compact; cx-platform-store#18).
	compactions int
	// refs_delta counts the cxpack manifest's records past its refs
	// checkpoint (store_cxpack_refs.v, cx-private#1837): a checkpoint (a
	// new refs level, cx-platform-store#15) is taken past the floor.
	refs_delta int
	refs_gen   int // the generation of the newest refs image the manifest names
	refs_floor int // the checkpoint floor (0 = store_refs_floor's rule; tests lower it)
	// #784 S2b (store_cxpack_ckpt_bg.v): a checkpoint whose images and
	// manifest/sidecar temps a background writer is putting on disk, and
	// whether this flush may start one (the group-commit leader's flushes).
	ckpt_job &CkptJob = unsafe { nil }
	bg_ckpt  bool
	// cx-platform-store#73: the stack is adopted in memory (a background
	// freeze) but the manifest on disk has never carried a refs header — a
	// store's first checkpoint until its job is adopted. Alias records stay
	// name-object records (A/X) meanwhile: an inline one (N/Y) under a
	// header-less manifest is what a reopen after a kill there refuses.
	cold_unheaded bool
	// #784 W1 (W=64): the group-commit leader's flush notes a due checkpoint
	// here instead of freezing it at once; the leader freezes it, still under
	// the op-lock, while the batch's log fsync runs on another thread
	ckpt_defer bool
	ckpt_due   bool
	// cx-private#784 lever (2) (store_cxpack_seal_bg.v): a full active log a
	// background worker is sealing into a segment
	seal_job &SealJob = unsafe { nil }
	// cold_cap — the largest cold image (refs level, lineage segment) a
	// checkpoint or seal merges into, in records (0 = cold_merge_cap; tests
	// lower it). cx-platform-store#16: see store_cold_cap.
	cold_cap int
	// #603 O(delta) flush bookkeeping: doc_scanned = doc_order prefix already
	// manifest-scanned (new docs live past it); alias_dirty = alias names
	// whose values changed since the last flush; has_removals gates the
	// (rare) tombstone scans. Together they turn the per-mutation cxpack
	// flush from O(live) map scans into O(delta) — the watermark-diff
	// guards stay (self-healing unchanged), only the CANDIDATE SET shrinks.
	doc_scanned  int
	alias_dirty  []string
	has_removals bool
	// cx-platform-store#20: live keys whose root an overwrite changed since
	// the last flush (a ref advance): each gets a D/B record with its root
	doc_over_dirty []string
	// cx-platform-store#21: every doc / alias removed since the last flush
	// (its T / Y record leads the next delta, so a re-add after it replays
	// at the end), and the alias_order prefix already written (aliases
	// added since live past it, as new docs live past doc_scanned)
	doc_removed   []string
	alias_removed []string
	alias_scanned int
	// #614 group-commit: while flush_hold > 0, store_append DEFERS durability
	// — file:// records buffer in held_recs, incremental backends just mark
	// flush_dirty — and store_flush_release performs ONE backend flush for
	// the whole scope (one segment pack + one manifest append for cxpack,
	// instead of one per mutation). The caller acknowledges nothing until
	// release returns, so the durability contract moves to the SCOPE
	// boundary, never disappears.
	flush_hold  int
	flush_dirty bool
	// cx-private#2037 P21X: the sink's length when the outermost scope
	// opened — the keys past it are the scope's own (its off-lock probe)
	olp_from int
	// cx-platform-store#26 / #99 F1: the collector budget (MB) of a local
	// columnar table's bulk session (its first put-docs call to its last
	// close; 0: none)
	bulk_gc_term int
	// https://github.com/cx-home/v/issues/125 S1b-S: the collector headroom floor (MB) a journal's
	// run append holds from its first appended page to the store's last close (0: none;
	// store_jrn_gc_floor.v)
	jrn_gc_floor int
	// cx-platform-store#99: a put-docs call's working lists, held by the
	// bulk session and reused (store_put_docs_lists.v; nil: none yet)
	put_lists &PutDocsLists = unsafe { nil }
	// cx-platform-store#99 P5: the bulk session's put-docs workers
	// (store_put_docs_pool.v; nil: none yet)
	put_pool &PutDocsPool = unsafe { nil }
	// cx-platform-store#99: the buffer a lineage stream's key is built in
	// (store_feed_append_k, under the op lock)
	feed_key []u8
	held_recs   []string
	// cx-platform-store#26: the outermost release of a put-docs batch on
	// file:// writes its held records as ONE CRC-framed `G` record
	// (store_batch_frame), so replay keeps the batch whole or drops it whole;
	// on a local columnar table it commits the batch as ONE part (slice 3)
	batch_frame bool
	// test seam (store_put_docs_test.v): the next outermost release fails
	// before it reaches the backend, as a failed write would
	fail_flush_once bool
	// https://github.com/cx-home/cx-platform-store/issues/220: a commit under a journal
	// append failed and the open store holds its entry (jrn_append_held_err): the last
	// close writes what it holds, or answers why it could not (store_held_write)
	append_held bool
	// a store that writes its records itself (file://, a local columnar table's delta log):
	// append_commit: the release under way is a journal append's, so its records are kept
	// when the write fails; held_owed: how many of held_recs, from the first, are kept so
	append_commit bool
	held_owed     int
	// #617: a background segment-fold worker is live for this store (spawned
	// by store_cxpack_fold_kick; at most one — this flag is the guard).
	// store_stdlib_builtin's single-owner try-lock refusal treats contention
	// against this INTERNAL worker as wait-your-turn, never as a user handle
	// race. #1411: read and written through sync.stdatomic, set under the
	// op-lock by the kick and cleared by the worker only AFTER its last
	// store_lock_exit — so it is never false while the worker holds the lock
	// (the refusal path reads it without the lock, by construction).
	fold_running u64
	// ckpt_sweeps — checkpoint file sweeps running on their own threads
	// (store_ckpt_sweep; cx-private#2037 P32X): a join and a close wait them out
	ckpt_sweeps u64
	// mp_path — the cxpack manifest's path under mp_root (store_cxpack_flush_at)
	mp_path string
	mp_root string
	// cx-private#2037 P28X M5 (B): the monotonic time (ns) of the newest
	// checkpoint adopt or freeze — a fold that would begin within one
	// heartbeat (flush_interval_ms) of it is counted (and, with
	// CX_2037_FOLDLEAN=1, waits that heartbeat out: no stacking)
	fold_quiet_ns u64
	// obj_flushed is the sink-tail durability watermark (#299): the count of
	// obj_sink's objects (kept in insertion order) already durable in obj_backend, so an incremental flush persists
	// only the tail — O(delta) per mutation, never O(sink). Advanced by an
	// incremental flush; reset by the snapshot persist path and by
	// pc_reclaim (which rebuilds the sink map, invalidating any prefix count).
	// The pack backend keeps its own durable index (obj_pack.packs); 0 elsewhere.
	obj_flushed int
	// s3_refs is the s3 substrate's refs-manifest position (cx-platform-store
	// #110, store_s3_refs.v): the base's generation, the last part written in
	// it and the parts past its last segment. Zero elsewhere.
	s3_refs S3RefsState
	// remote pins the network config for a URL-dispatched byte-source backend
	// (s3://, http(s)://). Non-nil ⇒ ops route over the transport per key
	// rather than the in-memory docs map (which stays empty). nil for
	// mem:///file:///cxpack. (#91)
	remote &RemoteBackend = unsafe { nil }
	// #129-A object-graph backend (cxpack): the LIVE source of truth is the
	// in-memory object sink + a store-hash → doc-root map, NOT `docs`. Docs are
	// content-addressed into the subtree object graph on put and reconstructed on
	// get, so identical subtrees dedup and a one-field edit shares every untouched
	// subtree object — in memory, not just on disk. `docs` stays empty for this
	// backend; `doc_order` remains the ordered store-hash list. nil for the
	// docs-backed backends (mem/file). See store_objgraph.v.
	obj_sink  cxstore.ObjectSink
	obj_roots map[string][]u8
	// E3 lineage (#708 + I5 stream-4 W4, store profile §5.1): the ONE
	// per-ref advance log read by BOTH the fixed `store:log` porcelain and
	// the XSP wire feed — the local view and the remote subscription can
	// never disagree. Live mutations append through store_feed_append (the
	// funnels: put_canonical/put_raw, delete_local, alias_set/delete_local,
	// store_ref_advance_local); load/replay paths set the maps directly and
	// SEED instead (store_feed_seed at open) — a rebuild is history
	// compacted to a snapshot, never a burst of live events. Positions are
	// dense per stream ('docs' is one stream; refs/aliases are per-name).
	// FL-1 (#764): on the local durable substrates the lineage is DURABLE —
	// each act also appends to the .cxstore-lineage sidecar (store_lineage.v)
	// and a verified boot reload restores epoch/floors/positions, so a
	// prior-boot resume cursor RESUMES. feed_boot is the durable EPOCH
	// token a positioned cursor must present; adv_floor holds each stream's
	// retention floor (acts at or below it were compacted away). A cursor
	// outside the retained window — wrong epoch, below a floor, above a
	// head — is REFUSED loudly (CXER5020) and re-seeds; never served
	// silently divergent. Clone/migrate destinations copy state without
	// events (their lineage starts at the destination open's seed — fresh
	// epoch; positions are per-store, never transplanted).
	advances  []StoreAdvance
	adv_pos   map[string]i64
	adv_floor map[string]i64
	// cx-platform-store#27: the named refs that have a stream, so a head set
	// is built from the docs plane, the aliases plane and these, never by a
	// walk of every alias's stream
	adv_refs  map[string]bool
	feed_boot string
	// FL-1 durable-lineage sidecar bookkeeping: the sidecar path ('' = no
	// local durable substrate), whether live acts append to it (false while
	// seeding / on read-only handles), and the sidecar's record count (the
	// bounded-retention compaction trigger).
	lineage_path    string
	lineage_active  bool
	lineage_records int
	// #784 S2a: acts staged inside a cxpack group-commit scope, written with
	// ONE sidecar append by the flush that covers them (store_lineage_drain)
	lineage_pend []string
	// gd_buf (cx-private#2037 P22X step 5, CX_2037_LEANAPP=1): the text a cxpack flush's
	// delta writes its records in, kept from flush to flush (the active log copies it)
	gd_buf []u8
	// cx-platform-store#26: a put-docs batch on a local columnar table stages
	// no record texts (lin_defer, set for the batch): its acts wait in
	// ms.advances from index lin_defer_from (-1: none) and its release
	// renders and appends them on a worker (lin_drain: the worker in flight,
	// joined before the commit's manifest; store_lineage_drain_spawn)
	lin_defer      bool
	lin_defer_from int = -1
	lin_drain      []thread
	// cx-platform-store#99 slice 3b: the lineage phase's working memory, held
	// while a bulk session is on (bulk_gc_term) and reused from commit to
	// commit: the drain worker's byte list and the seal's segment image with
	// its offset lists. The two workers run at the same time, one of each, so
	// each has its own; store_bulk_gc_release drops both.
	lin_drain_buf []u8
	lin_enc       LinEncScratch
	// cx-private#2037 P23X (CX_2037_CKLEAN): the refs checkpoint's freeze
	// encodes the hot tier through lists held from checkpoint to checkpoint
	// (store_ck_encode_level; the image itself is new each time, the level's)
	ck_eb   ColdEncBuf
	ck_docs []ColdDoc
	ck_als  []ColdAlias
	ck_lin  LinEncScratch
	// cx-platform-store#99: the calling thread's put-docs allocation meter
	// (store_put_docs_alloc.v): on while a put-docs call runs, the phase it
	// charges and gc_thread_allocated at its last change; the op-lock holder's
	put_alloc_on   bool
	put_alloc_ph   int
	put_alloc_tid  u64
	put_alloc_mark u64
	// cx-platform-store#99 slice 2: the staging part it charges while the
	// split is on (store_put_stage_split_on; store_put_stage_sub)
	put_alloc_sub int
	// cx-platform-store#17: the cxpack manifest's and the lineage sidecar's
	// held append descriptors (open once; the manifest's fsync is on its own
	// descriptor). Closed with the store's last handle.
	manifest_log cxstore.HeldAppend
	lineage_log  cxstore.HeldAppend
	// cx-platform-store#31: the record log a single-document mutation appends
	// to before it answers — the `file` document store's index log, a local
	// columnar table's delta log — held open across appends and flushed at
	// each commit's level (W1-DUR). Closed with the store's last handle and
	// when a columnar commit removes the delta log.
	rec_log cxstore.HeldAppend
	// W1-DUR (store.md §10.1): the store's default commit durability (full
	// unless the open named another level), and the group commit's batch
	// level — the strongest any commit staged since the last flush asked for
	// (batch_noted: some commit noted one). A commit names its own level with
	// the `durability` opt (put-doc's opts, journal append's attribution);
	// next_level carries a scope's level to its release (next_set: named).
	durability  cxstore.Durability
	// DUR-1 (store.md §10.1): at `background`, the flusher (store_bg_flush.v)
	// makes one `full` flush of the store's logs at most every
	// flush_interval_ms; nil at every other level
	flush_interval_ms int = 100
	// gather_max_ns — the most a commit leader's gather lasts on this store
	// (store.md §10.1; the open's `gather-max-ms`, 8 ms by default; 0: never)
	// (cx-private#2037 READ 3: CX_2037_GATHER_MS overrides the 8 ms default)
	gather_max_ns i64 = gc_gather_env_ns()
	// cx-platform-store#59, #60: the last document an index follow decoded
	// (store_follow_doc), shared by every index that folds it after
	doc_memo_key string
	doc_memo     cx.Node
	// cx-platform-store#57: the trees this write's puts stored, by key, for the
	// indexes that follow it (store_follow_doc reads them instead of reading the
	// document back); emptied once the write's follows ran (store_follow_done)
	fresh map[string]cx.Node
	// cx-platform-store#59, #60: counts the changes that move the store's
	// live order (a delete, a reload, a view swap — never an append), so an
	// index that folded at the current count knows its prefix still holds
	// with no positional read (store_order_moved)
	order_epoch u64
	// cx-platform-store#111: counts the refs-sets that replaced a live key's root (a ref
	// advance, store_root_replaced): the document at that key changed in place, so every
	// state kept for the keys alone (DocSet: the summary, the kept lists, the doc-cache's
	// sources) is of another document set
	root_gen u64
	bg_flush          &StoreBgFlusher = unsafe { nil }
	batch_level cxstore.Durability
	batch_noted bool
	// cx-platform-store#151 P1: the strongest level the commits asked since the
	// last background job of each kind (store_job_kind_*; store_take_job_level)
	job_level [3]cxstore.Durability
	job_noted [3]bool
	next_level  cxstore.Durability
	next_set    bool
	// the group-commit leader pins its batch's level for the flush it runs
	level_pinned bool
	pinned_level cxstore.Durability
	// cx-private#2037 P33X: the leader's last batch flushed `full` — its next
	// one will likely too, so a checkpoint job waits for that flush to cover
	// its last file (store_ckpt_defer_ms)
	lead_full bool
	// cx-platform-store#17: the root directory and its manifest are known to
	// exist (made or seen by this store since it opened). The manifest is
	// replaced by rename, never removed, while the store is open — the root
	// lock keeps every other writer out — so once true, a flush skips the
	// per-put mkdir_all (stat + access) and exists() walks it otherwise paid
	// whenever the manifest was not held open, which in a put-doc stream is
	// every flush (~14 % of a single writer's put in a `sample`).
	manifest_made bool
	// cx-platform-store#17 group commit (shared stores' put-doc): the staged
	// ticket counter (op-lock) and the commit state (its own mutex).
	gc_staged u64
	gc_state  &GroupCommit = unsafe { nil }
	// cx-platform-store#213 B: a commit store_bg1_commit wrote left its other steps to the
	// flusher's next pass (store_bg_settle)
	bg1_owed bool
	// the flusher's last settle failed (store_bg_settle): commits go through the group commit until
	// a settle succeeds
	bg1_err string
	// cx-platform-store#15: the sealed prefix of the lineage (a mapped image,
	// store_lineage_cold.v) — `advances` / `adv_pos` then hold only the acts
	// and heads since the seal — its generation, and the CRC of the refs
	// checkpoint this store opened from (the seal is trusted only with it).
	lin_cold &LinStack = unsafe { nil }
	// the sealed heads an append read of `lin_cold` off the op-lock
	// (store_lin_memo_put, cx-private#2037 W2); under the op-lock
	lin_memo &LinMemo = unsafe { nil }
	lin_gen  int
	// cx-platform-store#26: the lineage segment merge in flight on a worker
	// (store_lineage_merge_bg.v); lin_merge_hold keeps a done job unseen by a
	// put-docs commit's seal (tests); lin_merge_min is the fewest acts a group
	// needs to go to the worker (tests set 0)
	lin_merge      &LinMergeJob = unsafe { nil }
	lin_merge_hold bool
	lin_merge_min  int = lin_merge_bg_min
	// cx-platform-store#26: the worker removing the segment files the last
	// lineage publish stopped naming (store_lineage_sweep); lin_sweep_paths is
	// the list it got and lin_sweeps the workers started (tests)
	lin_sweep_th    thread
	lin_sweep_on    bool
	lin_sweep_paths []string
	lin_sweeps      int
	// cx-platform-store#26: a commit lists its directory once. lin_listed /
	// col_listed: the directory was listed since the open (or since a publish
	// that failed) — until then a lineage publish / a columnar adopt lists it
	// for the files nothing names; after, the files a commit stops naming go
	// by name. lin_lists / col_lists count the listings (tests)
	lin_listed bool
	lin_lists  int
	col_listed bool
	col_lists  int
	refs_crc string
	// FL-2 (#885) s3 bucket-lineage bookkeeping (store_s3_lineage.v): the
	// current generation (boot trusts the highest generation with a full
	// object) and the next segment sequence — single-writer names, minted by
	// the daemon that owns the store. Handle bookkeeping, like the sidecar
	// fields above: it never travels in the reload swap.
	lineage_gen i64
	lineage_seq i64
	// cx-platform-store#115 S2: the act records written past the generation's
	// last rollup (an s3 subtree store) — the 256th act PUTs them with itself
	// as the next rollup
	lineage_tail []string
	// W5 erasure (xsp store profile §7b.1): `erased` maps a lawfully-shredded
	// doc hash → the attributed `[erased …]` tombstone's canonical text —
	// the three-way get discriminator's substrate (never-existed / corrupt /
	// erased). erased_order keeps deterministic enumeration for the feed
	// seed and snapshot writers; erased_roots maps a former doc ROOT (hex) →
	// doc hash for the object-wire discriminator (objects-get `erased=true`);
	// erased_dirty is the #603 O(delta) flush list against erased_manifested.
	// The tombstone SURVIVES compaction and restart (E manifest/index
	// records) — attribution always survives (erasure_compliance §6). A
	// later re-put of the same content SUPERSEDES the tombstone (the
	// T-record re-put precedent; the lineage keeps both acts).
	// https://github.com/cx-home/cx-platform-fabric/issues/36 L1: payload address -> the byte count
	// of its `$cx:serialize` text, for a journal payload over the run lane's bound that the node
	// lane hashed (its text is that serialization plus one LF); fabric's bytes= reads it with no write
	pay_bytes map[string]i64
	erased            map[string]string
	erased_order      []string
	erased_roots      map[string]string
	erased_dirty      []string
	erased_manifested map[string]bool
	// cx-platform-store#115 S3 (store_s3_lazy_names.v): what an s3 / remote
	// subtree open did NOT read. names_lazy maps an encrypted store's alias
	// NAME HASH (hex of cxstore.object_name(name)) → doc hash for the A / X
	// records replayed without their name object, in names_lazy_order; a
	// lookup by name hashes the name, a listing reads the names first.
	// erased_lazy maps an erased doc hash → its tombstone object (hex) for
	// the E records replayed without their tombstone: the hash is in
	// `erased` (presence answers) with '' until a read asks for the text.
	names_lazy       map[string]string
	names_lazy_order []string
	names_lazy_known map[string]string // name hash → name, for a pending alias set / removed by name since the open
	erased_lazy      map[string]string
	// #637 demand paging: `lazy_objects` marks a store opened WITHOUT the
	// whole-graph slurp — open populates only the refs layer (manifest replay
	// + doc_order/aliases) and objects resolve on first touch through the
	// composite getter. `obj_cache` holds those paged-in objects. It is
	// DELIBERATELY separate from obj_sink: the sink's insertion order is the
	// flush watermark (obj_flushed / persist_objects_from), so caching reads
	// there would re-persist already-durable objects on the next mutation.
	// Reads self-verify at the backend (object_name(payload) == hash), so a
	// corrupt object refuses LOUDLY at first touch — never a silent wrong doc
	// (#129-C posture preserved; the whole-graph check moves to `verify`).
	lazy_objects bool
	obj_cache    map[string][]u8
	// obj_pack is the DURABLE object substrate for the cxpack backend — a pack-backed
	// ObjectBackend (#76 / spec §2, §7.1). Object persistence/resolution route through
	// the seam (put_object / getter_of) rather than hardcoded write_pack/open_pack, so
	// `cxpack` is now ONE implementation of the universal object model. It owns the
	// object-layer durability watermark (which objects are in a persisted pack) and the
	// segment count; this MemStore owns only the REFS layer (obj_roots + the manifest
	// watermarks below). nil for the docs-backed backends (mem/file/remote).
	obj_pack &cxstore.PackObjectBackend = unsafe { nil }
	// pack_seal — the active log's seal point in objects (cx-platform-store#11);
	// 0 is the default (cxstore.pack_active_seal_objects). 1 seals on every
	// flush: the segment-per-flush shape the cases that pin segment files and
	// their crash windows open their stores with.
	pack_seal int
	// obj_backend is the durable object substrate for the NON-pack object-graph
	// backends (spec §7.2+): object-per-key on local-fs (cxobj://, DirObjectBackend),
	// s3 object-per-key, or the remote object wire. The document
	// engine runs over it through the seam exactly as it does over the pack backend —
	// objects persist via put_object and resolve via the composite getter (the live
	// obj_sink for in-session writes, this backend for everything persisted). none for
	// mem (in-memory only — obj_sink IS the store) and for cxpack (uses obj_pack).
	obj_backend ?cxstore.ObjectBackend
	// #114 (PR-E) encryption-at-rest: when set (open-opt `encrypt-key-id=<id>` on a
	// local object substrate), the durable object backend is an
	// EncryptingObjectBackend keyed by this tenant key-id — objects are AEAD-sealed
	// at rest (envelope: per-object DEK wrapped by the KEK), keyed by the PLAINTEXT
	// hash so the object graph / dedup / structural sharing are UNCHANGED. The KEK is
	// resolved from env `CX_STORE_KEK_<id>` (fail-closed if absent — never a silent
	// ephemeral key that would lose data on restart). '' ⇒ no encryption.
	enc_key_id string
	// store.md §11.1 (owner decision 100 (a)): a table document's column digests, by
	// document key (loaded from `.cxstore-cols/digests` on first use), and, on a
	// mem:// store, the column objects themselves.
	tc_loaded bool
	tc_digest map[string]string
	tc_whole  map[string]bool // keys whose column digest is a K line's (one pass over the file)
	tc_mem    map[string][]u8
	// #229 encryption-at-rest for the PACK substrate: when enc_key_id is set on a
	// cxpack store, this EncryptingWrapper seals every object into an AEAD
	// envelope keyed by the PLAINTEXT hash and stages it on obj_pack (opened in
	// KEYED mode, v2 packs) through the KeyedObjectBackend seam — the object
	// graph/dedup are unchanged, only the at-rest bytes are ciphertext. nil for
	// plaintext stores and non-pack backends (cxobj wraps via obj_backend).
	obj_pack_enc &cxstore.EncryptingWrapper = unsafe { nil }
	// #129-B incremental cxpack manifest (REFS) watermarks (empty for the other
	// backends). doc_manifested / alias_manifested record which manifest D/C/A entries
	// are currently live on disk, so a flush appends only the delta — new entries plus
	// T/X tombstones for removed ones. The object-layer watermark (which objects are
	// durable) lives on obj_pack.
	doc_manifested   map[string]bool
	alias_manifested map[string]string
	// #129-D introspection cache (cxpack object-graph only; -1/0 for the others).
	// The dedup gauges (logical-vs-distinct objects) need a graph walk, so it is
	// recomputed only when the (doc_count, object_count) fingerprint changes — a
	// scrape over an unchanged store never re-walks, so the metrics plane can't be
	// turned into an O(graph) CPU amplifier (the same "no client may degrade the
	// shared service" discipline observability.v enforces for cardinality).
	graph_stats_docs    int = -1 // doc-count fingerprint of the cached walk
	graph_stats_objects int = -1 // object-count fingerprint of the cached walk
	graph_logical       i64 // Σ live-doc objects if NOTHING were shared
	graph_distinct      int // distinct objects reachable from the live docs
	// #129 D5 columnar: whether the most recent flush/load promoted ≥1 top-level
	// scalar field to its own typed column (so [$store:query] can push a column
	// projection + scalar predicate down to a columnar scan). false ⇒ the
	// collection is stored blob-only (__cx_key + __cx_doc) and queries materialize
	// rows. The full canonical doc ALWAYS rides in __cx_doc regardless, so promotion
	// is a pure pushdown projection — never the reconstruction source. Only
	// meaningful for the columnar backend.
	columnar_pushdown bool
	// cx-platform-store#14: the local columnar store's durable DELTA LOG
	// (`<path>.cxstore-delta`, the file:// index wire format). A single-document
	// mutation appends its record there — O(record), durable before the op
	// answers — and the records are committed as a part (cx-platform-store#26
	// slice 3, store.md §8) once they pass store_columnar_commit_recs, at
	// gc/persist, before a pushdown query reads the parts, at close, and at a
	// writable open that finds a log. columnar_delta_recs counts the log's
	// records.
	columnar_delta_recs int
	// the strongest level a record of the delta log was flushed at (the log a
	// writable open finds reads `full`): the commit that removes the log
	// seals at least that strongly (store_columnar_seal_flush, #47)
	columnar_delta_level cxstore.Durability
	// cx-platform-store#26 slice 3: a local columnar table's parts (store.md §8)
	// — the manifest's part list and the decoded-part cache; its key index
	// levels are the cold tier (`cold`, a ColdStack of CXREFS05 images whose
	// roots point at part rows). nil for columnar-over-s3 (one object).
	col &ColState = unsafe { nil }
	// #129 D5 (G3-Q5=b) columnar over s3: when set, the columnar file bytes are
	// stored as a SINGLE s3 object (one PUT/GET) at columnar_s3_key via this
	// injected transport (the same S3Transport seam the s3 subtree backend uses, so
	// the §9 gate runs hermetically against a stub). none ⇒ file:// substrate
	// (bytes land at ms.root). The s3 object IS a standard Parquet/Arrow file.
	columnar_s3     ?S3Transport
	columnar_s3_key string
	// #891 sharing identity for the s3 case. The transport is an opaque seam
	// (an S3Transport interface, deliberately stubbable), so the addressing
	// parts are recorded here rather than reached for through it: endpoint +
	// bucket + columnar_s3_key IS "the same store" for same-root sharing. The
	// endpoint is part of it because one bucket name on two endpoints is two
	// different stores. Empty for the file:// case, which keys on ms.root.
	columnar_s3_endpoint string
	columnar_s3_bucket   string
	// cx-platform-store#26: an s3 table's per-open cache path (the parts layout
	// held locally, published object for object); ms.root stays empty
	columnar_cache string
	// #129 D5 (G3-Q3=a) declared schema: when a columnar store is opened with
	// `?schema=<path>`, this holds the schema TEXT (a cx-stdlib/validate `[schema …]`
	// shape). Every put is then validated against it and a non-conforming doc is
	// REJECTED (CXER1115) — pinning the table's shape. '' ⇒ inference (the default).
	columnar_schema string
	// cx-platform-store#111 slice R: every MemStore field is classified in store_kept_registry_test.v — a new kept state joins it with its reader
	// store.md §6.5 (cx-private#800 member 2, #798): the declared typed
	// value-range indexes — derived, rebuildable seek layers over the row-path
	// scan (store_range_index.v). nil ⇒ none declared (the scan is unchanged).
	range_ix &RangeIndexSet = unsafe { nil }
	// store.md §6.8 (cx-platform-store#40): the declared spatial indexes —
	// derived, rebuildable seek layers for final-step geo conjuncts
	// (store_spatial_index.v). nil ⇒ none declared.
	spatial_ix &SpatialIndexSet = unsafe { nil }
	// store.md §6.5a (cx-platform-store#43): the element-name index — a
	// derived, rebuildable pruning layer over the row-path scan
	// (store_name_index.v). nil ⇒ off (the `name-index` open-opt turns it on).
	name_ix &NameIndex = unsafe { nil }
	// store.md §6.5d (cx-platform-store#93): the decoded-document cache — up to N
	// decoded documents by content hash, read by the scan (store_doc_cache.v).
	// nil ⇒ none (the `doc-cache` open-opt sets N).
	doc_cache &DocCache = unsafe { nil }
	// store.md §6.6a (cx-platform-store#93): the column cache — the columns a planar
	// query's column scans read, per path, up to BYTES (store_col_cache.v).
	// nil ⇒ none (the `col-cache` open-opt sets BYTES).
	col_cache &ColCache = unsafe { nil }
	// cx-platform-store#101: the catalog summary — the tables, columns and counts the
	// catalogs (pg_catalog, information_schema) answer, kept for the document set it was
	// read from (store_sql_catalog_summary). nil ⇒ not read yet.
	sql_cat &SqlCatalogSummary = unsafe { nil }
	// cx-platform-store#109: the standing visit — the finished visit of the documents kept
	// with what it built, which a put's next reader continues (store_col_catch_up). nil ⇒
	// none: the next statement that needs the summary or a list visits.
	col_stand &ColStand = unsafe { nil }
	// store.md §6.6a (cx-platform-store#108): what `col-warm=true`'s visit at the open
	// read and kept (store_col_warm_apply); `ran` false ⇒ no such visit.
	col_warm ColWarm
	// cx-platform-store#108 slice L: one visit of the documents at a time for a store whose
	// sessions make it ahead of their hold (store_visit_ahead; taken BEFORE the op lock, never
	// while holding it; allocated on first use under the op lock).
	visit_lock &sync.Mutex = unsafe { nil }
	// the documents decoded by store_doc_node, and the calls of store-iter-docs (atomic;
	// read by tests and diagnostics)
	doc_loads       u64
	iter_docs_calls u64
	// the object-graph documents store_doc_text rendered back to text (atomic; read by
	// tests: cx-private#2106 R2 — a journal read takes the node, not the text)
	doc_texts u64
	// store.md §6.9 (cx-platform-store#39): the stored full-text index — a
	// maintained, persisted ft Index over the documents (store_ft_index.v).
	// nil ⇒ off (the `ft-index` open-opt turns it on).
	ft_ix &StoreFtIndex = unsafe { nil }
	// store.md §6.10 (cx-platform-store#41): the triple index — a derived,
	// rebuildable pruning layer for the graph verbs (store_triple_index.v).
	// nil ⇒ off (the `triple-index` open-opt turns it on).
	triple_ix &TripleIndex = unsafe { nil }
	// store.md §6.7 (cx-private#801): the declared visibility lattice (the
	// `visibility` open option), and the class-corpus addresses this handle has
	// served (projected hash -> `<true hash>@<class>`) — derived, rebuildable,
	// never authority.
	vis         VisLattice
	vis_on      bool
	vis_derived map[string]string
	// #1939: class|true-hash → class address (in-class hash links; derived,
	// rebuildable, never authority — store_vis_links.v)
	vis_links map[string]string
	// #1939 S2-3b: class-scoped replication — the objects of every class
	// view this mount has served at a class (class → sink), the class root of
	// each served class address (class|address → root), and the erase
	// generation they were built at: an erase drops them (an erased
	// document's class objects are never served again). Derived, rebuildable,
	// never authority (store_vis_repl.v).
	vis_objs     map[string]&cxstore.ObjectSink
	vis_roots    map[string][]u8
	vis_gen      int // bumped by every erase advance
	vis_objs_gen int // vis_gen when vis_objs/vis_roots were last reset
}

// ── file:// persistence ──────────────────────────────────────────────
//
// The file backend persists the whole store model to a single
// length-prefixed index file under `root`. Records carry an explicit byte
// length so doc text and alias names may contain any bytes (newlines,
// tabs) without an escaping pass. doc_order / alias_order are preserved by
// record order, so a reopened store enumerates identically.

const store_index_name = '.cxstore-index'

fn store_path_from_url(url string) string {
	// The `file` location is everything after `file://`, verbatim — supporting both
	// absolute (`file:///abs` → `/abs`) and relative (`file://./rel` → `./rel`,
	// `file://rel` → `rel`) paths, as the retired `cxpack://`/`cxobj://` tokens did.
	// (No host-authority form: a local file store is a path, not `file://host/…`.)
	if url.starts_with('file://') {
		return url['file://'.len..]
	}
	return url
}

// store_write_index streams the snapshot to `path`, record by record, through
// libc's FILE buffering — the whole index is never materialized in memory
// (#283). The former single-Builder encode needed a contiguous buffer tracking
// the index size: once the marine helm's index passed 32 MB, the Builder's
// doubling asked vgc for >64 MB — larger than an arena, so a dedicated
// oversized arena slot — and at arena exhaustion every persist died (the #277
// field OOM, `store_encode_index` in both crash traces). Streaming bounds the
// persist's allocation to one record HEADER at a time; doc bodies are written
// straight from the strings the store already holds. A failed or aborted
// write removes the partial file so the temp+rename caller never renames a
// torn snapshot into place.
fn store_write_index(ms &MemStore, path string) ! {
	mut f := os.create(path)!
	mut ok := false
	defer {
		f.close()
		if !ok {
			os.rm(path) or {}
		}
	}
	f.write_string('CXSTORE\tv1\n')!
	for h in ms.doc_order {
		body := ms.docs[h]
		if store_root_is_blob(ms, h) {
			f.write_string(store_blob_record_header(h, body.len))!
		} else {
			f.write_string(store_doc_record_header(h, body.len))!
		}
		f.write_string(body)!
		f.write_string('\n')!
	}
	for a in ms.alias_order {
		hash := ms.aliases[a]
		f.write_string(store_alias_record_header(a.len, hash))!
		f.write_string(a)!
		f.write_string('\n')!
	}
	for h in ms.erased_order {
		tomb := ms.erased[h] or { continue }
		f.write_string(store_erase_record_header(h, tomb.len))!
		f.write_string(tomb)!
		f.write_string('\n')!
	}
	// cx-platform-store#31: a snapshot is a compaction, flushed full before the
	// rename makes it the index (store.md §10.1: compactions are always full)
	f.flush()
	if !cxstore.durable_sync(f.fd, .full) {
		return error('index snapshot flush failed: ${os.posix_get_error_msg(C.errno)}')
	}
	ok = true
}

// store_read_exact fills exactly n bytes from the buffered reader into a fresh
// string, or reports none on a short/torn stream. Each iteration reads into a
// chunk sized to min(remaining, 64 KiB) — the exact length caps the read so it
// can never overrun the record boundary into the next header. NOT a shared
// slice window: `mut w := buf[got..]` binds a COPY in V, so reads into it are
// silently discarded (verified: every replayed payload came back NUL-filled).
fn store_read_exact(mut br io.BufferedReader, n int) ?string {
	if n < 0 {
		return none
	}
	if n == 0 {
		return ''
	}
	mut buf := []u8{len: n}
	mut got := 0
	for got < n {
		remaining := n - got
		csz := if remaining < 65536 { remaining } else { 65536 }
		mut chunk := []u8{len: csz}
		k := br.read(mut chunk) or { return none }
		if k <= 0 || k > csz {
			return none
		}
		unsafe { C.memcpy(&u8(buf.data) + got, chunk.data, k) }
		got += k
	}
	return buf.bytestr()
}

// store_read_index replays the index file into ms record-by-record through a
// buffered reader — the file is never materialized as one string (#283: the
// open path was the read-side twin of the monolithic snapshot encode, peaking
// at ~2x index size — the whole-file string plus the per-body copies — right
// at boot). Peak transient is now the reader's buffer plus one record body.
// Tolerance is unchanged from the previous whole-string decode: a torn or
// malformed tail stops the replay and keeps every record before it (the
// temp+rename snapshot writer makes a torn HEAD impossible; a torn tail is an
// interrupted append).
fn store_read_index(path string, mut ms MemStore) ! {
	mut f := os.open(path) or { return }
	defer {
		f.close()
	}
	mut br := io.new_buffered_reader(reader: f)
	// Header line ('CXSTORE\tv1') — absent/torn ⇒ empty store, as before.
	br.read_line() or { return }
	recs := store_replay_records(mut br, mut ms)!
	// Seed the append-log record count from what was just replayed, so the
	// compaction heuristic (store_append) measures redundancy against the
	// on-disk log it actually inherited (#74 Defect 1).
	ms.log_records = recs
}

// StoreStrReader reads a string's bytes — a `G` frame's verified payload
// replays through the same record loop as the index.
struct StoreStrReader {
	data []u8
mut:
	pos int
}

fn (mut r StoreStrReader) read(mut buf []u8) !int {
	if r.pos >= r.data.len {
		return io.Eof{}
	}
	n := copy(mut buf, r.data[r.pos..])
	r.pos += n
	return n
}

// store_replay_records applies the index records `br` holds, in order,
// stopping at the first torn or unknown one; it answers how many it applied.
fn store_replay_records(mut br io.BufferedReader, mut ms MemStore) !int {
	mut recs := 0
	for {
		line := br.read_line() or { break }
		parts := line.split('\t')
		if parts.len < 3 {
			break
		}
		if parts[0] == 'G' {
			// cx-platform-store#26: a put-docs batch, one frame — applied
			// only when whole and its CRC matches; a torn batch is dropped
			// whole, with everything after it (a torn tail)
			payload := store_read_exact(mut br, parts[1].int()) or { break }
			store_read_exact(mut br, 1) or { break }
			if !store_batch_frame_ok(payload, parts[2]) {
				break
			}
			mut sr := StoreStrReader{
				data: payload.bytes()
			}
			mut sub := io.new_buffered_reader(reader: sr)
			recs += store_replay_records(mut sub, mut ms)!
		} else if parts[0] == 'D' {
			hash := parts[1]
			if hash.starts_with('code:') {
				// A3 (RULED 2026-08-08): a legacy code:-keyed record is REFUSED
				// LOUDLY — its key was never the hash of the stored bytes (the
				// retired computation-identity keying), so no read path may
				// admit it. No tolerance window: re-ingest through put-blob.
				return error('E_STORE_INTEGRITY_MISMATCH: legacy code: record ${hash} — the computation-identity-keyed store form is retired (F1-prime/A3); re-ingest the source through put-blob')
			}
			body := store_read_exact(mut br, parts[2].int()) or { break }
			// trailing record newline
			store_read_exact(mut br, 1) or { break }
			recs++
			if !store_docmap_has(ms, hash) {
				ms.docs[hash] = body
				ms.doc_order << hash
			}
			store_replay_clear_erased(mut ms, hash) // a later put supersedes a tombstone
		} else if parts[0] == 'B' {
			// F1' opaque blob: raw bytes, key = hash(raw). Replay records state
			// only; the raw-hash verification runs at EVERY read
			// (store_get_blob_local) — strictly stronger for this
			// error-return-less replay path than a load-time-only check.
			hash := parts[1]
			body := store_read_exact(mut br, parts[2].int()) or { break }
			store_read_exact(mut br, 1) or { break }
			recs++
			if !store_docmap_has(ms, hash) {
				ms.docs[hash] = body
				ms.doc_order << hash
			}
			ms.blob_kind[hash] = true
			store_replay_clear_erased(mut ms, hash)
		} else if parts[0] == 'A' {
			hash := parts[2]
			name := store_read_exact(mut br, parts[1].int()) or { break }
			store_read_exact(mut br, 1) or { break }
			recs++
			store_alias_put(mut ms, name, hash)
		} else if parts[0] == 'T' {
			// #291 doc tombstone (header-only record): REMOVE the doc. Replay
			// order decides, so a later D record for the same hash re-adds it
			// (delete → re-put comes back). A pre-tombstone index simply never
			// carries T records and replays exactly as before.
			recs++
			store_delete_local(mut ms, parts[1])
		} else if parts[0] == 'X' {
			// #298 alias tombstone (A's length-prefixed payload shape): REMOVE
			// the alias. Replay order decides — a later A record re-adds it.
			name := store_read_exact(mut br, parts[1].int()) or { break }
			store_read_exact(mut br, 1) or { break }
			recs++
			store_alias_remove_in(mut ms, name)
		} else if parts[0] == 'E' {
			// W5 erased tombstone (§7b.1): record the attributed erasure (the
			// doc's removal rode its own T record). Replay order decides — a
			// later D record for the same hash supersedes the tombstone.
			tomb := store_read_exact(mut br, parts[2].int()) or { break }
			store_read_exact(mut br, 1) or { break }
			recs++
			store_replay_apply_erased(mut ms, parts[1], tomb)
		} else {
			break
		}
	}
	return recs
}

// store_sweep_stale_tmp removes orphaned `.cxstore-index.tmp.<pid>` snapshot
// temps left behind by a writer that died between store_persist's temp write
// and its atomic rename (#292 — the marine helm's store dir carried four
// 0-byte orphans from the pre-#284 OOM-death era). Safe by construction: a
// tmp sibling is either from a dead writer of THIS store or the in-flight
// persist of the live owner (the port-as-mutex process model admits no second
// live writer), so a tmp whose pid suffix is not a live process is garbage.
// kill(pid, 0) probes liveness; only ESRCH (no such process) qualifies for
// removal — 0/EPERM mean the pid is alive (possibly under another uid) and a
// non-numeric suffix is not ours to touch. The live index is never a
// candidate (the required `.tmp.` prefix excludes it). Called only from a
// WRITABLE flat open: a read-only handle holds no write grant, so it must
// not delete files.
fn store_sweep_stale_tmp(root string) {
	prefix := store_index_name + '.tmp.'
	entries := os.ls(root) or { return }
	for e in entries {
		if !e.starts_with(prefix) {
			continue
		}
		suffix := e[prefix.len..]
		if suffix == '' || !suffix.bytes().all(it.is_digit()) {
			continue
		}
		pid := suffix.int()
		if pid <= 0 || C.kill(pid, 0) == 0 {
			continue // live process — possibly an in-flight persist
		}
		if C.errno != C.ESRCH {
			continue // EPERM etc.: the pid exists beyond our sight — keep
		}
		os.rm(os.join_path(root, e)) or {}
	}
}

// store_persist_err maps a persist/flush failure onto the store error space
// (#213/#217 never-lie rule: an op whose durable write failed raises — never a
// phantom success): a substrate auth rejection → CXER1131, a backend rate-limit
// → CXER1132, everything else → CXER1116 E_STORE_WRITE_FAILED. The in-memory
// state stays authoritative for the open handle, and the watermark-diff flush
// re-attempts the pending delta on the next persist (self-healing).
fn store_persist_err(ms &MemStore, msg string) cx.Node {
	if msg.contains('status 401') || msg.contains('status 403') || msg.contains('auth rejected') {
		return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: ${ms.url}: ${msg}')
	}
	if msg.contains('status 429') {
		return mk_err('cx-err:CXER1132', 'E_STORE_RATE_LIMIT: ${ms.url}: ${msg}')
	}
	return mk_err('cx-err:CXER1116', 'E_STORE_WRITE_FAILED: ${ms.url}: ${msg}')
}

// store_held_write — the last close of a store that holds an entry whose append was told its
// commit failed (append_held, https://github.com/cx-home/cx-platform-store/issues/220; store.md
// F6: the next successful persist lands it): one more commit of what is staged, and a device
// flush of the logs (the failed commit's may be the step that failed). '' when both were made,
// else why not. The caller holds the op-lock.
fn store_held_write(mut ms MemStore) string {
	ms.append_held = false
	store_flush_hold(mut ms)
	ms.flush_dirty = true
	store_flush_release(mut ms) or { return err.msg() }
	mut ok := true
	for i in 0 .. 4 {
		fd := store_bg_dup(ms, i)
		if fd >= 0 && !cxstore.active_log_fsync(fd, .full) {
			ok = false
		}
	}
	return if ok { '' } else { '${ms.backend} ${ms.root}: log fsync failed' }
}

// store_persist writes the current store model to `root/.cxstore-index`.
// A no-op for the mem backend. A durable-write failure PROPAGATES (`!`) so the
// op that triggered it raises (store_persist_err) instead of acknowledging a
// write that didn't land; the in-process state remains authoritative for the
// open handle and the next successful persist self-heals.
fn store_persist(mut ms MemStore) ! {
	// #628: persists serialize on the reentrant op-lock (see store_append).
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	if ms.backend == 'cxpack' {
		// #129-B: incremental — flush only the delta since the last persist
		// (removals included, as manifest tombstones), not a whole-pack snapshot.
		store_cxpack_flush(mut ms)!
		return
	}
	if ms.backend == 'cxobj' {
		// §7.2: local-fs object-per-key subtree — objects written per-key, refs
		// delta appended to the manifest, all through the universal seam.
		store_cxobj_flush(mut ms)!
		return
	}
	if ms.backend == 's3' {
		// §7.3: s3 object-per-key subtree — objects PUT per-key, refs snapshot to
		// the manifest key, all through the universal seam.
		store_s3_flush(mut ms)!
		return
	}
	if ms.backend == 'columnar' {
		// #129 D5: document-model store with a columnar at-rest encoding — the live
		// collection is serialized column-wise to a Parquet/Arrow file (gated).
		$if cxstore_columnar ? {
			store_columnar_flush(mut ms)!
		}
		return
	}
	if ms.backend != 'file' || ms.root == '' {
		return
	}
	os.mkdir_all(ms.root) or { return error('file ${ms.root}: mkdir failed: ${err.msg()}') }
	idx := os.join_path(ms.root, store_index_name)
	// Temp-file + atomic rename: the snapshot replaces the whole index; a torn
	// truncate-in-place write would lose every doc on a crash mid-write.
	tmp := idx + '.tmp.${os.getpid()}'
	store_write_index(ms, tmp) or {
		return error('file ${ms.root}: index snapshot write failed: ${err.msg()}')
	}
	os.mv(tmp, idx) or {
		os.rm(tmp) or {}
		return error('file ${ms.root}: index snapshot rename failed: ${err.msg()}')
	}
	// cx-platform-store#31: the held index log is on the replaced inode
	cxstore.held_replaced()
}

// store_doc_record_header / store_alias_record_header /
// store_tombstone_record / store_alias_tombstone_record are the single source
// of the index wire format's record headers — shared by the append log
// (store_doc_record / store_alias_record / the tombstones) and the streamed
// snapshot (store_write_index), so a log always replays identically through
// store_read_index (dedup for docs, last-write-wins for aliases, removal for
// tombstones — with replay ORDER deciding, so a re-put doc / re-set alias
// after its tombstone comes back).
fn store_doc_record_header(h string, body_len int) string {
	return 'D\t${h}\t${body_len}\n'
}

fn store_alias_record_header(alias_len int, hash string) string {
	return 'A\t${alias_len}\t${hash}\n'
}

// store_tombstone_record is the T (doc tombstone) record (#291) — the header
// IS the whole record (no payload; the third field keeps the uniform
// three-column header shape). Appended by delete-doc so deletion rides the
// same O(1) append path as puts and alias updates instead of rewriting the
// whole snapshot; cxpack manifests' T/X tombstones are the precedent. The
// snapshot writer never emits tombstones — compaction folds them away.
fn store_tombstone_record(h string) string {
	return 'T\t${h}\t0\n'
}

// store_alias_tombstone_record is the X (alias tombstone) record (#298) — the
// alias-plane sibling of T, completing the cxpack-manifest T/X precedent.
// It mirrors the A record's length-prefixed payload shape (alias names may
// contain any bytes; the '0' third field keeps the uniform 3-column header).
// Appended by delete-alias so alias removal rides the O(1) append path; the
// snapshot writer never emits it — compaction folds it away.
fn store_alias_tombstone_record_header(alias_len int) string {
	return 'X\t${alias_len}\t0\n'
}

fn store_alias_tombstone_record(alias string) string {
	return '${store_alias_tombstone_record_header(alias.len)}${alias}\n'
}

// store_blob_record_header / store_blob_record — the 'B' (F1' opaque blob)
// record: the same length-prefixed payload shape as 'D', but the key is the
// hash of the RAW payload bytes; verification uses the raw-bytes rule at
// every read (store_get_blob_local), never canonicalization.
fn store_blob_record_header(h string, body_len int) string {
	return 'B\t${h}\t${body_len}\n'
}

fn store_blob_record(h string, raw string) string {
	return store_blob_record_header(h, raw.len) + raw + '\n'
}

fn store_doc_record(h string, body string) string {
	return '${store_doc_record_header(h, body.len)}${body}\n'
}

// store_erase_record is the E (erased tombstone) record (W5, xsp store
// profile §7b.1): the doc-level lawful shred's attributed evidence. Payload =
// the `[erased …]` tombstone's canonical text. Unlike T/X, the SNAPSHOT
// writer EMITS it — attribution survives compaction (erasure_compliance §6).
fn store_erase_record_header(h string, body_len int) string {
	return 'E\t${h}\t${body_len}\n'
}

fn store_erase_record(h string, tombstone string) string {
	return '${store_erase_record_header(h, tombstone.len)}${tombstone}\n'
}

fn store_alias_record(alias string, hash string) string {
	return '${store_alias_record_header(alias.len, hash)}${alias}\n'
}

// store_append — #74 Defect 1: append ONE record to the file:// index rather
// than rewriting the entire index on every mutation (the per-op O(n) →
// O(n^2)-total cost that made file:// unusable past a few thousand keys). The
// log replays through store_read_index, so an append-only file reads back
// identically to a snapshot. mem:// is a no-op. When the log accumulates
// materially more records than live state (from alias updates / re-puts) it is
// compacted back to a snapshot via store_persist, keeping replay O(live) and
// appends amortized O(1). A durable-write failure PROPAGATES (`!`), matching
// store_persist — the triggering op raises instead of acknowledging a write
// that didn't land.
// store_flush_hold opens a #614 group-commit scope: mutations inside it
// stay in-memory-staged; durability lands at the matching release. Nestable.
// #628: the scope also TAKES the store's reentrant op-lock, so a whole
// journal append (entry doc + entry alias + head meta + head alias) is
// atomic against a sibling handle's writers — the hash chain can never
// interleave — and releases it after the flush lands.
fn store_flush_hold(mut ms MemStore) {
	store_lock_enter(mut ms)
	if ms.flush_hold == 0 {
		ms.olp_from = ms.obj_sink.len()
	}
	ms.flush_hold++
}

// store_flush_release closes a group-commit scope; the OUTERMOST release
// performs one backend flush covering every held mutation. A flush failure
// propagates exactly as a per-op failure does (the op-in-progress raises;
// in-process state stays authoritative; the next flush self-heals).
fn store_flush_release(mut ms MemStore) ! {
	defer {
		store_lock_exit(mut ms)
	}
	keep := ms.append_commit
	ms.append_commit = false
	if ms.flush_hold > 0 {
		ms.flush_hold--
	}
	if ms.flush_hold > 0 {
		return
	}
	// cx-platform-store#26: a put-docs batch's commit on a local columnar
	// table drains its lineage records on a worker, beside its part and level
	// work; the commit joins it before its manifest, and every other way out
	// of this release joins it here
	if !(ms.batch_frame && store_columnar_is_local(ms) && store_lineage_drain_spawn(mut ms)) {
		store_lineage_drain(mut ms)
	}
	defer {
		store_lineage_drain_join(mut ms)
		// a batch's part writer no commit took (the release ended before
		// its commit) is joined and its files go, under the op lock
		$if cxstore_columnar ? {
			store_columnar_parts_early_drop(mut ms)
		}
	}
	if !ms.flush_dirty && ms.held_recs.len == 0 {
		return
	}
	ms.flush_dirty = false
	if ms.fail_flush_once {
		ms.fail_flush_once = false
		ms.held_recs = []
		return error('injected flush failure (test seam)')
	}
	if ms.backend == 'file' && ms.held_recs.len > 0 {
		n := ms.held_recs.len
		recs := if ms.batch_frame {
			store_batch_frame(ms.held_recs.join(''))
		} else {
			ms.held_recs.join('')
		}
		held := ms.held_recs
		ms.held_recs = []
		store_append_file_now(mut ms, recs, n) or {
			store_held_keep(mut ms, held, keep)
			return err
		}
		ms.held_owed = 0
		return
	}
	if store_columnar_is_local(ms) && (ms.held_recs.len > 0 || ms.batch_frame) {
		if ms.batch_frame {
			// cx-platform-store#26 slice 3: a put-docs batch is ONE commit —
			// its part and level, not its records in the delta log
			held := ms.held_recs
			ms.held_recs = []
			$if cxstore_columnar ? {
				store_columnar_commit(mut ms) or {
					store_held_keep(mut ms, held, false)
					return err
				}
			}
			ms.held_owed = 0
			return
		}
		n := ms.held_recs.len
		recs := ms.held_recs.join('')
		held := ms.held_recs
		ms.held_recs = []
		$if cxstore_columnar ? {
			store_columnar_append_delta(mut ms, recs, n) or {
				store_held_keep(mut ms, held, keep)
				return err
			}
		}
		ms.held_owed = 0
		return
	}
	ms.held_recs = []
	// cx-platform-store#17: a scope's commit (a put-docs, a journal append)
	// starts its refs checkpoint and its log seal as background jobs, as the
	// group-commit leader's do (#784 S2b, lever (2); store.md §10.1 "One
	// device flush per background job"): the writer stages the next commit
	// while a job encodes, merges and writes its images — run on the writer,
	// they were ~29 % of a single writer's 1M-row put-docs load
	// (store_flush_release_bg_test.v)
	was := ms.bg_ckpt
	ms.bg_ckpt = true
	defer {
		ms.bg_ckpt = was
	}
	store_append_flush_backend(mut ms)!
}

// store_held_keep — the write of `held` failed on a store that writes its records itself: a
// journal append's (`all`) stay for the next commit, as a cxpack store's staged objects do
// (https://github.com/cx-home/cx-platform-store/issues/220; without them the next entry's record
// followed a gap: the reopened chain read seq-gap); any other commit's go, and what an earlier
// append left stays
fn store_held_keep(mut ms MemStore, held []string, all bool) {
	n := if all { held.len } else { ms.held_owed }
	ms.held_recs = held[..n].clone()
	ms.held_owed = n
}

// store_append_flush_backend runs the incremental backend flush once —
// the tail store_append performs per mutation outside a hold scope.
fn store_append_flush_backend(mut ms MemStore) ! {
	if ms.backend == 'cxpack' {
		store_cxpack_flush(mut ms)!
		return
	}
	if ms.backend == 'cxobj' {
		store_cxobj_flush(mut ms)!
		return
	}
	if ms.backend == 's3' {
		store_s3_flush(mut ms)!
		return
	}
	if ms.backend == 'columnar' {
		$if cxstore_columnar ? {
			store_columnar_flush(mut ms)!
		}
		return
	}
}

// ColPart is one part file of a local columnar table (store.md §8,
// cx-platform-store#26 slice 3): `<path>.part-<n>.<ext>`, its row count, and
// its promoted-column summary (an index into ColState.schemas — parts written
// alike share one).
struct ColPart {
	n      int
	rows   int
	schema int
}

// ColPartsOut — a commit's parts written on a worker: the parts, the schema
// list they extend, their files, or the error that stopped them
struct ColPartsOut {
	fail    string
	parts   []ColPart
	schemas []string
	fresh   []string
}

// ColState is a local columnar table's manifest in memory — its part list and
// the distinct promoted-column summaries (`c <type> <e|i> <name>` per promoted
// column, `t <name>` per top-level name, `d <name>` per name seen as a root or
// deeper than depth 1) — and the last part decoded (its keys and documents in
// row order): the one part a read holds, so a scan in store order decodes each
// part once.
@[heap]
struct ColState {
mut:
	// the node lane's trees of the hot documents, by store key: the part
	// writer reads them instead of parsing the canonical texts (#29)
	nodes      map[string]cx.Node
	parts      []ColPart
	schemas    []string
	next       int = 1 // the next file number (parts and levels share it)
	legacy     bool // opened from the single-file layout; the first commit converts it
	cache_n    int = -1
	cache_keys []string
	cache_docs []string
	// cx-platform-store#26: the refs-level merge in flight on a worker
	// (store_columnar_merge_bg.v); merge_hold keeps a done job unseen (tests)
	merge      &ColMergeJob = unsafe { nil }
	// cx-platform-store#99 P3c: the group merges' working memory, reused by
	// one merge at a time (store_refs_merge_alloc.v; nil: none yet)
	merge_scr &ColdMergeScratch = unsafe { nil }
	merge_hold bool
	// the fewest records (level sizes) a group needs to go to the worker; a
	// smaller one merges on the commit (tests set 0)
	merge_bg_min int = col_merge_bg_min
	// cx-platform-store#26: a put-docs batch's part writer, started while its
	// aliases stage (store_columnar_parts_early): the worker, the part number
	// and the hot rows it was started on; how many batches started one and
	// how many commits took theirs; early_off keeps a batch from starting one
	// (tests: the part a commit writes itself)
	early_th      []thread ColPartsOut
	early_base    int
	early_rows    int
	early_started int
	early_used    int
	early_off     bool
	// cx-platform-store#99: a commit's working memory, held from commit to
	// commit (store_columnar_commit_body): the level's records and roots, its
	// aliases and the encode's image and lists
	cdocs []ColdDoc
	cals  []ColdAlias
	roots []u8
	enc   ColdEncBuf
	pbuf  &ColPartBuf = &ColPartBuf{}
}

// store_columnar_pending answers whether a local columnar table holds records
// since its last commit that a commit would land (the delta log's, or — once
// the table has parts — any hot record). A single-file table with no log
// reads from its file as it is.
fn store_columnar_pending(ms &MemStore) bool {
	if ms.columnar_delta_recs > 0 {
		return true
	}
	if ms.col == unsafe { nil } || ms.col.legacy {
		return false
	}
	return ms.doc_order.len > 0 || ms.aliases.len > 0 || ms.cold_dead.len > 0
		|| ms.cold_alias_dead.len > 0
}

// store_columnar_is_local reports a columnar store over a local file (the
// delta-log arm, cx-platform-store#14); columnar-over-s3 has no append.
fn store_columnar_is_local(ms &MemStore) bool {
	return ms.backend == 'columnar' && ms.columnar_s3 == none && ms.root != ''
}

fn store_append(mut ms MemStore, rec string) ! {
	// #628: durable appends serialize on the store's reentrant op-lock (a
	// no-op re-enter inside a verb guard or a flush scope; the real
	// acquisition for direct jrn/fabric-layer calls on a shared store).
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	// #614: inside a group-commit scope, defer — release flushes once.
	if ms.flush_hold > 0 {
		ms.flush_dirty = true
		if (ms.backend == 'file' || store_columnar_is_local(ms)) && ms.root != '' {
			ms.held_recs << rec
		}
		return
	}
	if ms.held_owed > 0 {
		// a journal append's records wait for this commit: they go before it
		store_flush_hold(mut ms)
		ms.held_recs << rec
		ms.flush_dirty = true
		store_flush_release(mut ms)!
		return
	}
	if ms.backend == 'cxpack' {
		// #129-B: incremental append — new objects go to a fresh segment pack and
		// the new manifest entries are appended (the `rec` wire-format string is a
		// file:// artifact; the cxpack live graph is the source of truth).
		store_cxpack_flush(mut ms)!
		return
	}
	if ms.backend == 'cxobj' {
		store_cxobj_flush(mut ms)!
		return
	}
	if ms.backend == 's3' {
		store_s3_flush(mut ms)!
		return
	}
	if ms.backend == 'columnar' {
		// Parquet is write-once-per-file, so a local columnar store appends the
		// mutation's record to its durable delta log and compacts the file only
		// when the log outgrows the snapshot (cx-platform-store#14: the per-op
		// whole-file rewrite made N puts O(N^2)). The s3 arm has no append — a
		// single object is PUT whole, as before.
		$if cxstore_columnar ? {
			if store_columnar_is_local(ms) {
				store_columnar_append_delta(mut ms, rec, 1)!
			} else {
				store_columnar_flush(mut ms)!
			}
		}
		return
	}
	if ms.backend != 'file' || ms.root == '' {
		return
	}
	store_append_file_now(mut ms, rec, 1)!
}

// store_rec_log_append appends `recs` to the store's record log at `path`
// (cx-platform-store#31) through its held descriptor and flushes it at the
// commit's level (W1-DUR, store.md §10.1): the group-commit leader's pinned
// batch level, else the strongest level a commit noted since the last flush,
// else the store's default. A log that does not exist yet is created with its
// header first (and its directory). Answers whether this append created it.
fn store_rec_log_append(mut ms MemStore, path string, recs string) !bool {
	ms.rec_log.level = if ms.level_pinned { ms.pinned_level } else { store_take_flush_level(mut ms) }
	if ms.rec_log.append_string(path, recs, true)! {
		return false
	}
	os.mkdir_all(os.dir(path)) or { return error('mkdir ${os.dir(path)} failed: ${err.msg()}') }
	os.write_file(path, 'CXSTORE\tv1\n') or { return error('create ${path} failed: ${err.msg()}') }
	if !ms.rec_log.append_string(path, recs, true)! {
		return error('${path} vanished after its create')
	}
	return true
}

// store_append_file_now writes `recs` (n records, pre-joined) to the file://
// index in ONE append on its held descriptor, flushed at the commit's level
// (cx-platform-store#31) — the per-op path passes a single record; a #614
// group-commit release passes the whole held scope.
fn store_append_file_now(mut ms MemStore, recs string, n int) ! {
	tr := fab_trace_on()
	t0 := time.sys_mono_now()
	idx := os.join_path(ms.root, store_index_name)
	// cx-platform-store#31: one write on the held descriptor, flushed at the
	// commit's level — no existence check, size probe, open or close per op
	created := store_rec_log_append(mut ms, idx, recs) or {
		// a torn record is cut back, so the next append never lands behind a
		// record replay would stop at (cx-platform-store#26)
		t := ms.rec_log.torn_from()
		if t >= 0 {
			os.truncate(idx, u64(t)) or {}
		}
		ms.rec_log.close()
		return error('file ${ms.root}: index append failed: ${err.msg()}')
	}
	if created {
		ms.log_records = n
		return
	}
	ms.log_records += n
	t_appended := time.sys_mono_now()
	// Compaction: when redundancy builds up (each alias update / re-append adds
	// a record without growing live state), snapshot the live model and reset
	// the log to live size. Insert-only workloads append zero redundancy, so
	// this never fires for them.
	live := ms.doc_order.len + ms.alias_order.len
	mut compacted := false
	if ms.log_records > 2 * live + 64 {
		store_persist(mut ms)!
		ms.log_records = live
		compacted = true
	}
	if tr {
		t_done := time.sys_mono_now()
		eprintln('[fab-trace side=store step=file-append recs=${n} bytes=${recs.len} log-records=${ms.log_records} live=${live} io-us=${(t_appended - t0) / 1000} compact=${compacted} compact-us=${(t_done - t_appended) / 1000}]')
	}
}

// StoreRegistry holds every open Store keyed by integer handle. Process
// -global and impure — shared across all callers in the process.
//
// The `@[has_globals]` file attribute enables module-level state without
// the `-enable-globals` CLI flag (same as stdlib_random.v / stdlib_uuid.v
// / code/cabi.v). The registry is held behind a nil-default `voidptr`
// global (the proven code/cabi.v streaming-sink form) and lazily
// allocated on first use, since a value initializer carrying a `map`
// field is not const-evaluable.
@[heap]
struct StoreRegistry {
mut:
	stores  map[int]&MemStore
	next_id int
	// #628: ids retired by store-close. A closed HANDLE's later ops must
	// report CXER1130 (the spec's closed-store error), not "unknown handle" —
	// and on a shared store the id must stop resolving to the still-live
	// sibling view.
	closed map[int]bool
}

__global (
	g_store_reg voidptr
)

// g_store_reg_lock guards the registry map (#628: registration, lookup, the
// same-root dedupe scan, and close's id retirement can race across threads).
const g_store_reg_lock = &sync.Mutex(sync.new_mutex())

fn store_reg() &StoreRegistry {
	if g_store_reg == unsafe { nil } {
		r := &StoreRegistry{
			stores: map[int]&MemStore{}
		}
		g_store_reg = voidptr(r)
	}
	return unsafe { &StoreRegistry(g_store_reg) }
}

fn store_register(ms &MemStore) int {
	mut l := unsafe { g_store_reg_lock }
	l.@lock()
	mut reg := store_reg()
	reg.next_id++
	id := reg.next_id
	reg.stores[id] = ms
	l.unlock()
	// E3 lineage (§5.1): establish the advance log ONCE per MemStore,
	// before any live mutation can interleave — the registry is the single
	// point every fresh store passes through. FL-1 (#764): reload the
	// verified durable sidecar when one exists (positions survive the
	// restart); else seed compacted-from-snapshot and write the initial
	// sidecar.
	mut m := unsafe { ms }
	store_feed_open(mut m)
	return id
}

pub fn store_lookup(id int) ?&MemStore {
	mut l := unsafe { g_store_reg_lock }
	l.@lock()
	reg := store_reg()
	ms := reg.stores[id] or {
		l.unlock()
		return none
	}
	l.unlock()
	return ms
}

// store_read_release maps afresh every open store's mapped files — the refs
// levels' and lineage segments' images and the held packs (ColdImage.renew,
// PackObjectBackend.renew_held: the same bytes at the same addresses, so a
// reader reads on) — so the pages a burst of reads faulted in leave the
// process's resident set (cx-platform-store#88, store.md §10.1 Resident
// memory). A write renews them at each adopt and segment, but a daemon that
// only serves reads adopts nothing: after three passes of a 120,000-entry
// stream its mappings kept 71 MB resident (packs 42, refs levels 28) of a
// 117 MB RSS over a 13 MB live heap. Each store under its op-lock, the one
// every unmap runs under, and only while it is still registered.
fn store_read_release() {
	mut l := unsafe { g_store_reg_lock }
	l.@lock()
	mut ids := []int{}
	mut seen := map[u64]bool{}
	for id, ms in store_reg().stores {
		k := u64(voidptr(ms))
		if k !in seen {
			seen[k] = true
			ids << id
		}
	}
	l.unlock()
	for id in ids {
		mut ms := store_lookup(id) or { continue }
		store_lock_enter(mut ms)
		if live := store_lookup(id) {
			if voidptr(live) == voidptr(ms) {
				store_renew_maps(mut ms)
			}
		}
		store_lock_exit(mut ms)
	}
}

fn store_renew_maps(mut ms MemStore) {
	if ms.cold != unsafe { nil } {
		for lv in ms.cold.levels {
			if lv.im != unsafe { nil } {
				mut im := lv.im
				im.renew()
			}
		}
	}
	if ms.lin_cold != unsafe { nil } {
		for sg in ms.lin_cold.segs {
			if sg.im != unsafe { nil } {
				mut im := sg.im
				im.renew()
			}
		}
	}
	if ms.obj_pack != unsafe { nil } {
		mut b := ms.obj_pack
		b.renew_held()
	}
}

// store_id_closed reports whether a handle id was retired by store-close
// (#628: the CXER1130 closed-store contract survives per-handle retirement).
fn store_id_closed(id int) bool {
	mut l := unsafe { g_store_reg_lock }
	l.@lock()
	reg := store_reg()
	hit := id in reg.closed
	l.unlock()
	return hit
}

// store_find_shared returns an already-open WRITABLE store on the same
// canonical (backend, root) — the #628 same-root sharing dedupe — bumping its
// refcount under the registry lock. `key_fp` fingerprints the open options
// that shape at-rest bytes; a mismatch is the CALLER's to refuse (sharing
// with divergent options would silently apply one opener's options to the
// other's writes).
fn store_find_shared(backend string, root string, key_fp string) ?&MemStore {
	mut l := unsafe { g_store_reg_lock }
	l.@lock()
	mut reg := store_reg()
	for _, ms in reg.stores {
		if ms.is_open && !ms.read_only && ms.backend == backend && store_share_root(ms) == root {
			if store_share_fp(ms) == key_fp {
				mut m := unsafe { ms }
				m.open_count++
				l.unlock()
				return m
			}
			l.unlock()
			return none // caller refuses loudly (option mismatch on a live root)
		}
	}
	l.unlock()
	return none
}

// store_share_fp fingerprints the open options that shape a store's at-rest
// bytes — two writable opens may share the live MemStore only when they agree.
//
// #891: the columnar schema joins the fingerprint. It shapes the at-rest file
// layout exactly as encoding and compression do, so two writers declaring
// different schemas over one path are NOT sharing-compatible. The component is
// '' for every other backend, so their fingerprints are unchanged in meaning.
fn store_share_fp(ms &MemStore) string {
	return '${ms.enc_key_id}|${ms.model}|${ms.encoding}|${ms.compression}|${ms.columnar_schema}'
}

// store_share_root is the sharing IDENTITY of a store — what "the same store"
// means for #628 dedupe.
//
// For every local substrate that is `ms.root`, a filesystem path. #891 extends
// sharing to the columnar-over-s3 case, which has no local path at all: its
// identity is endpoint + bucket + object key. The endpoint belongs in it
// because one bucket name on two endpoints is two different stores, and using
// `ms.root` for this would be wrong — `root` is a filesystem path everywhere
// else and code that treats it as one must keep working.
fn store_share_root(ms &MemStore) string {
	if ms.backend == 'columnar' && ms.columnar_s3 != none {
		return store_share_root_s3(ms.columnar_s3_endpoint, ms.columnar_s3_bucket,
			ms.columnar_s3_key)
	}
	return ms.root
}

// store_share_root_s3 builds that identity from its parts, so the open site and
// the registry derive it the same way instead of spelling it twice.
fn store_share_root_s3(endpoint string, bucket string, key string) string {
	return 's3://${endpoint}/${bucket}/${key}'
}

// store_share_conflict reports whether root is open WRITABLE with different
// at-rest options (the refusal case store_find_shared signalled with none).
fn store_share_conflict(backend string, root string, key_fp string) bool {
	mut l := unsafe { g_store_reg_lock }
	l.@lock()
	reg := store_reg()
	for _, ms in reg.stores {
		if ms.is_open && !ms.read_only && ms.backend == backend && store_share_root(ms) == root {
			hit := store_share_fp(ms) != key_fp
			l.unlock()
			return hit
		}
	}
	l.unlock()
	return false
}

// ── #1005 cross-process writable-open guard ─────────────────────────────
//
// #628 (file/cxobj/cxpack) and #891 (columnar/sqlite) make a SECOND WRITABLE
// open of one root sound IN-PROCESS: it returns a second handle over the same
// live MemStore. That remedy is a process-global registry and cannot span
// processes by construction, so a second PROCESS opening the same root
// writable proceeded in silence and destroyed the root — two writers collide
// on segment numbering, the later flush clobbers the earlier's segment file,
// and the damage surfaces only at the NEXT open as `CXER1120
// E_STORE_INTEGRITY_MISMATCH` with a segment missing from the pack sequence
// (#993 measured it, 5 runs of 5). The supported cross-process shape on a
// local root is ONE writer + N READ-ONLY readers (journal.md §3.3); it was
// stated and unenforced, and is now enforced at open.
//
// MECHANISM: advisory `flock(2)` `LOCK_EX|LOCK_NB` on a sentinel file at the
// root. flock rather than an `O_EXCL` sentinel because of the staleness story:
//
//   THERE IS NONE. An flock lives on the open file DESCRIPTION, so the kernel
//   releases it when the holder's last descriptor closes — normal exit,
//   `_exit`, an unhandled signal, SIGKILL, an OOM kill, a V panic. A crashed
//   writer therefore CANNOT brick the root: the very next open takes the lock.
//   An O_EXCL sentinel would have to tell a crashed holder from a live one by
//   pid liveness plus a boot/start-time identity, and a pid recycled across a
//   reboot would then refuse a root that nothing holds — a brick, which is a
//   worse failure than the corruption being fixed. So the guard is built on the
//   one primitive whose release is the kernel's job, not a heuristic's.
//
// The sentinel's BYTES are only the holder's NAME (pid / host / url / since),
// for the refusal text. They are never the authority on whether the lock is
// held, so a record left behind by a crash cannot mislead anyone: whoever
// acquires the lock next truncates and re-stamps it, and a refusal is issued
// only when flock itself says the lock is taken — i.e. by a LIVE holder.
//
// The sentinel is never unlinked at close. Unlinking races a peer that already
// holds the file open (it would lock an unlinked inode while a third process
// creates a fresh one), and an idle sentinel costs one inode and one line.
//
// SCOPE. Writable opens of a substrate with a local root: `file` (all three
// framings — the flat document index, `cxobj`, `cxpack`) and local-file
// `columnar`. Read-only opens are EXEMPT by the discipline itself.
// `mem://` has no at-rest bytes; columnar-over-s3 has no local root to key on
// (its sharing identity is endpoint+bucket+key, #891) and no filesystem to
// lock — the object-store tier's own concurrency story, not this guard's.

const store_root_lock_name = '.cxstore-lock'

// RootLock is one held sentinel: the descriptor carrying the flock, plus an
// in-process refcount. The refcount exists because flock is per-DESCRIPTION —
// a second `flock` on a second descriptor conflicts even inside one process —
// so an in-process second writable open must refcount this lock rather than
// take it again. Which is also the correct semantics: an in-process second
// writable open is #628/#891 territory (a shared live view, or a loud
// option-mismatch refusal upstream of here), never this guard's business.
@[heap]
struct RootLock {
mut:
	f     os.File
	count int
}

@[heap]
struct RootLockReg {
mut:
	held map[string]&RootLock
	// roots already announced as unguarded (degrade-with-visibility, once
	// per root per process — never a per-open reprint).
	announced map[string]bool
}

__global (
	g_store_rootlocks voidptr
)

// g_store_rootlock_mu is held across the WHOLE acquire, file I/O included.
// Two threads racing the same root would otherwise both reach flock, and the
// loser would refuse against ITSELF (flock is per-description). Opens are not
// a hot path, so serializing them is free.
const g_store_rootlock_mu = &sync.Mutex(sync.new_mutex())

fn store_rootlock_reg() &RootLockReg {
	if g_store_rootlocks == unsafe { nil } {
		r := &RootLockReg{
			held:      map[string]&RootLock{}
			announced: map[string]bool{}
		}
		g_store_rootlocks = voidptr(r)
	}
	return unsafe { &RootLockReg(g_store_rootlocks) }
}

// store_root_lock_path derives the sentinel path. `file`/`cxobj`/`cxpack` open
// a DIRECTORY root, so the sentinel is a child of it; `columnar` opens a
// FILE root, so it is a sibling — one sentinel per store either way,
// and never a stray directory next to a user's database.
fn store_root_lock_path(backend string, root string) string {
	if backend in ['file', 'cxobj', 'cxpack'] {
		return os.join_path(root, store_root_lock_name)
	}
	return root + store_root_lock_name
}

// store_root_lock_holder reads the holder record for the refusal text. Empty
// when there is none, when it is unreadable, or when it is not ours to read —
// the refusal then says so instead of guessing.
fn store_root_lock_holder(path string) string {
	txt := os.read_file(path) or { return '' }
	line := txt.all_before('\n').trim_space()
	if !line.starts_with('cxstore-lock v1 ') {
		return ''
	}
	return line['cxstore-lock v1 '.len..]
}

// store_root_lock_refusal names the holder AND the way out. Both halves are
// load-bearing: a refusal that only says "conflict" turns a mis-wired
// deployment into a mystery, and #1005 exists because the failure was silent.
fn store_root_lock_refusal(root string, url string, holder string) string {
	who := if holder == '' { 'no holder record — the sentinel was empty' } else { holder }
	return 'E_STORE_OPEN_CONFLICT: ${root} is already open WRITABLE by another process (${who}) — ' +
		'the supported cross-process shape on a local root is ONE writer + N READ-ONLY readers ' +
		'(journal.md §3.3): two writers collide on segment numbering and leave the root structurally dead. ' +
		'RECOVERY: close that handle or end that process and reopen, or open this one READ-ONLY ' +
		'(`[\$store:open-opts URL [map read-only="true"]]`) — read-only opens are never gated. ' +
		'The lock is released by the kernel when its holder dies, so a crashed writer never keeps ' +
		'it: this refusal always names a LIVE holder. (${url})'
}

// store_root_lock_unsupported announces, once per root, that the guard is
// inactive here. Called with g_store_rootlock_mu held. Not a refusal: a
// filesystem that cannot honor advisory locks (some network mounts) would
// otherwise be unopenable, which is a worse outcome than the unguarded open it
// already had. Silent, though, it would be a security control failing open
// without saying so.
fn store_root_lock_unsupported(path string, why string) {
	mut reg := store_rootlock_reg()
	if path in reg.announced {
		return
	}
	reg.announced[path] = true
	eprintln('cx: note: the cross-process writable-open guard is INACTIVE for ${path} (${why}) — ' +
		'this substrate cannot honor advisory locks, so a second writer on this root is unguarded (#1005)')
}

// store_root_lock takes the guard. Returns the refusal node, or none on
// success (lock taken, or refcounted because this process already holds it).
fn store_root_lock(backend string, root string, url string) ?cx.Node {
	path := store_root_lock_path(backend, root)
	mut mu := unsafe { g_store_rootlock_mu }
	mu.@lock()
	defer {
		mu.unlock()
	}
	mut reg := store_rootlock_reg()
	if existing := reg.held[path] {
		mut e := unsafe { existing }
		e.count++
		return none
	}
	// The writable open arms create their root only AFTER this point, so the
	// sentinel's directory has to exist here.
	dir := if backend in ['file', 'cxobj', 'cxpack'] { root } else { os.dir(root) }
	if dir != '' && dir != '.' {
		os.mkdir_all(dir) or {
			return mk_err('cx-err:CXER1100',
				'E_STORE_UNRESOLVED_BACKEND: cannot create ${dir}: ${err.msg()}')
		}
	}
	// 'a+' = O_CREAT|O_APPEND|O_RDWR: creates when absent, and NEVER truncates
	// — merely opening the sentinel must not erase a live holder's record.
	mut f := os.open_file(path, 'a+', 0o644) or {
		store_root_lock_unsupported(path, 'cannot open the lock sentinel: ${err.msg()}')
		return none
	}
	// Close-on-exec (cx-private#2126 item 6): flock lives on the open file
	// description, so a fork/exec child that inherited this descriptor — the
	// native backend's background clang / ld, any process:spawn child — would hold
	// the root lock after our last close or our exit, and the next writable open
	// of the root would be refused naming a dead pid.
	C.fcntl(f.fd, C.F_SETFD, C.FD_CLOEXEC)
	if C.flock(f.fd, C.LOCK_EX | C.LOCK_NB) != 0 {
		en := C.errno
		holder := store_root_lock_holder(path)
		f.close()
		if en == C.EWOULDBLOCK || en == C.EAGAIN {
			return mk_err(store_err_open_conflict, store_root_lock_refusal(root, url, holder))
		}
		store_root_lock_unsupported(path, 'flock errno=${en}')
		return none
	}
	// Ours. Re-stamp the record so any later refusal names the CURRENT holder
	// and not whoever last crashed here.
	C.ftruncate(f.fd, 0)
	host := os.hostname() or { '?' }
	f.write_string('cxstore-lock v1 pid=${os.getpid()} host=${host} url=${url} since=${time.utc().format_rfc3339()}\n') or {}
	f.flush()
	reg.held[path] = &RootLock{
		f:     f
		count: 1
	}
	return none
}

// store_root_lock_take is the call-site form: takes the guard for a writable
// open and hands back the key to record on the MemStore (`lock_key`), released
// at close. READ-ONLY opens are EXEMPT — they never write, so N of them
// alongside the one writer IS the supported shape; and an empty root means
// there is no local filesystem identity to lock (mem://, columnar-over-s3).
fn store_root_lock_take(backend string, root string, read_only bool, url string) (string, cx.Node, bool) {
	if read_only || root == '' {
		return '', store_null(), true
	}
	if e := store_root_lock(backend, root, url) {
		return '', e, false
	}
	return store_root_lock_path(backend, root), store_null(), true
}

// store_root_unlock releases the guard for one key: the in-process refcount
// drops, and the last holder unlocks and closes the descriptor. Called from
// store-close when the last handle on a store goes, and from every open-time
// error path AFTER the lock was taken — a failed open must not leave the root
// locked for the life of the process.
fn store_root_unlock(key string) {
	if key == '' {
		return
	}
	mut mu := unsafe { g_store_rootlock_mu }
	mu.@lock()
	defer {
		mu.unlock()
	}
	mut reg := store_rootlock_reg()
	rl := reg.held[key] or { return }
	mut l := unsafe { rl }
	l.count--
	if l.count > 0 {
		return
	}
	C.flock(l.f.fd, C.LOCK_UN)
	l.f.close()
	reg.held.delete(key)
}

// ── #628 reentrant op-lock (shared-store serialization) ─────────────────
//
// One mutex per MemStore, acquired through owner-tid + depth bookkeeping so
// a verb's dispatch guard, the jrn/group-commit flush scope, and the
// mutation/read funnels NEST instead of self-deadlocking. Blocking: a
// shared store has two legitimate owners (e.g. an embedded publisher and a
// source pump on one root), so contention waits — the single-owner
// try-lock refusal in store_stdlib_builtin is unchanged for unshared
// handles.

// P7X (cx-private#2037) counters: the store write lock's outermost takes, how
// many are held now (any store), and the microseconds they were held (tests and the
// CX_COLD_STATS line read them)
__global (
	g_store_wl_takes   u64
	g_store_wl_held    u64
	g_store_wl_hold_us u64
	g_store_wl_gc_takes u64 // the group-commit leaders' takes (one a batch)
	// P7X LOCKTIME (cx-private#2037, read with CX_COLD_STATS): the takes that
	// found the lock held, their wait, and the hand-over — from the release
	// before them to the take, for a taker that was waiting at that release —
	// split by how the taker got it (trying awake / woken from its park)
	g_wl_stat         bool
	g_wl_wait_takes   u64
	g_wl_wait_ns      u64
	g_wl_ho_spin_n    u64
	g_wl_ho_spin_ns   u64
	g_wl_ho_wake_n    u64
	g_wl_ho_wake_ns   u64
	g_wl_hold_max_us  u64
	g_wl_step_ns      [8]u64 // the append hold's steps, us (wl_step)
	g_wl_step_holds   u64
	g_wl_step_nopre   u64 // loads under the hold with no head decoded off the lock
	g_wl_step_miss    u64 // speculation misses (chain hash + entry built under the hold)
	g_wl_long_n       u64 // holds over 1 ms, and their microseconds
	g_wl_long_us      u64
	// P24X READ (CX_COLD_STATS): the group-commit leader's take under the
	// store lock, by step (gs_step): us, and the steps over 1 ms (count, us)
	g_gs_us           [16]u64
	g_gs_long_n       [16]u64
	g_gs_long_us      [16]u64
	g_gs_takes        u64
	g_gs_take_us      u64
	g_gs_take_long_n  u64
	g_gs_take_long_us u64
	g_gs_freeze_waits u64 // freezes that let the lock go for a seal (their wait is in the freeze step)
	// cx-platform-store#213 B (CX_COLD_STATS): the leader's steps and a laned commit's
	// steps in nanoseconds (gs_add truncates each step to whole microseconds)
	g_gs_ns  [16]u64
	g_p2b_ns [12]u64
	g_p2b_n  u64
	g_p2b_b1 u64 // commits store_bg1_commit wrote
	g_p2b_settles u64 // flusher passes that made the owed steps (store_bg_settle)
	// the tail (design-store216d 07:48, owed 3): a laned commit's whole time and the flusher's
	// op-lock holds, in 100 ns buckets (the last: 409.6 us and over), and the longest of each
	g_p2b_lat      [4097]u64
	g_p2b_lat_max  u64
	g_p2b_hold     [4097]u64
	g_p2b_hold_max u64
)

fn C.__builtin_return_address(int) voidptr
fn C._dyld_get_image_header(u32) voidptr

// wl_image_hdr — the main image's load address for atos -l; macOS only (the
// loader call is dyld's: a linux or wasm32-emcc link has no such symbol, and
// the playground's wasm bundle failed to link on it — cx-private#2126 item 6)
fn wl_image_hdr() u64 {
	$if macos {
		return u64(C._dyld_get_image_header(0))
	} $else {
		return 0
	}
}

// P7X LOCKTIME sites: the hold of the outermost takes by (caller, caller's
// caller) — a fixed open-addressed table, claimed by CAS
const wl_sites = 256

__global (
	g_wl_site_ra0  [256]u64
	g_wl_site_ra1  [256]u64
	g_wl_site_n    [256]u64
	g_wl_site_us   [256]u64
	g_wl_site_lost u64
)

fn store_wl_site_add(ra0 voidptr, ra1 voidptr, us u64) {
	a := u64(ra0) | 1 // never 0 (an empty entry); return addresses are 4-aligned
	b := u64(ra1) | 1
	mut h := int(((a ^ (b * 0x9e3779b97f4a7c15)) >> 4) % u64(wl_sites))
	for _ in 0 .. wl_sites {
		cur := stdatomic.load_u64(&g_wl_site_ra0[h])
		if cur == 0 {
			mut want := u64(0)
			if C.atomic_compare_exchange_strong_u64(voidptr(&g_wl_site_ra0[h]), voidptr(&want), a) {
				stdatomic.store_u64(&g_wl_site_ra1[h], b)
			}
		}
		if stdatomic.load_u64(&g_wl_site_ra0[h]) == a {
			for stdatomic.load_u64(&g_wl_site_ra1[h]) == 0 {
			}
			if stdatomic.load_u64(&g_wl_site_ra1[h]) == b {
				stdatomic.add_u64(&g_wl_site_n[h], 1)
				stdatomic.add_u64(&g_wl_site_us[h], int(us))
				return
			}
		}
		h = (h + 1) % wl_sites
	}
	stdatomic.add_u64(&g_wl_site_lost, 1)
}

// store_wl_sites_line — the 10 sites holding the lock longest (atos -o <bin>
// -l <hdr> <ra>)
fn store_wl_sites_line(appends u64) string {
	a := if appends > 0 { f64(appends) } else { 1.0 }
	mut idx := []int{}
	for i in 0 .. wl_sites {
		if g_wl_site_n[i] > 0 {
			idx << i
		}
	}
	idx.sort_with_compare(fn (x &int, y &int) int {
		ux := g_wl_site_us[*x]
		uy := g_wl_site_us[*y]
		return if ux > uy { -1 } else if ux < uy { 1 } else { 0 }
	})
	mut out := 'wl-sites hdr=0x${wl_image_hdr():x} lost=${g_wl_site_lost}'
	for k, i in idx {
		if k >= 10 {
			break
		}
		out += ' [ra=0x${g_wl_site_ra0[i]:x} ra1=0x${g_wl_site_ra1[i]:x} takes-per-append=${f64(g_wl_site_n[i]) / a:.2f} hold-us-per-append=${f64(g_wl_site_us[i]) / a:.2f} hold-us-per-take=${f64(g_wl_site_us[i]) / f64(g_wl_site_n[i]):.1f}]'
	}
	return out
}

// store_wl_stat_take — after a take, with the lock held (P7X LOCKTIME)
fn store_wl_stat_take(ms &MemStore, lk &JrnLock, t_ask u64) {
	if lk.how == 0 {
		return
	}
	t := ms.lock_t0
	stdatomic.add_u64(&g_wl_wait_takes, 1)
	stdatomic.add_u64(&g_wl_wait_ns, int((t - t_ask) / 1000)) // us
	rel := stdatomic.load_u64(&ms.lock_rel)
	if rel > t_ask && t >= rel {
		if lk.how == 1 {
			stdatomic.add_u64(&g_wl_ho_spin_n, 1)
			stdatomic.add_u64(&g_wl_ho_spin_ns, int(t - rel))
		} else {
			stdatomic.add_u64(&g_wl_ho_wake_n, 1)
			stdatomic.add_u64(&g_wl_ho_wake_ns, int(t - rel))
		}
	}
}

// wl_step — the time since `t` to step `k` of the append's hold (us); the now
@[inline]
fn wl_step(k int, t u64) u64 {
	n := time.sys_mono_now()
	stdatomic.add_u64(&g_wl_step_ns[k], int((n - t) / 1000))
	return n
}

// gs_step — the time since `t` to step `k` of the leader's take (us, and
// over 1 ms); the now
@[inline]
fn gs_step(k int, t u64) u64 {
	n := time.sys_mono_now()
	gs_add(k, n - t)
	return n
}

@[inline]
fn gs_add(k int, ns u64) {
	us := ns / 1000
	stdatomic.add_u64(&g_gs_us[k], int(us))
	stdatomic.add_u64(&g_gs_ns[k], int(ns))
	if us > 1000 {
		stdatomic.add_u64(&g_gs_long_n[k], 1)
		stdatomic.add_u64(&g_gs_long_us[k], int(us))
	}
}

const gs_step_names = ['run', 'post', 'lineage-drain', 'pre-flush', 'flush-outside-flush_at',
	'post-flush', 'ckpt-freeze', '-', 'f-ckpt-adopt', 'f-stage', 'f-delta', 'f-log-append',
	'f-seal', 'f-commit', 'f-tail', 'f-backend+seal-poll']

// store_gc_steps_line — the leader's take by step: us summed over the run,
// and the steps over 1 ms (count / us) (P24X step 1 READ)
fn store_gc_steps_line() string {
	mut out := 'gc-steps takes=${stdatomic.load_u64(&g_gs_takes)} take-us=${stdatomic.load_u64(&g_gs_take_us)} takes-over-1ms=${stdatomic.load_u64(&g_gs_take_long_n)} takes-over-1ms-us=${stdatomic.load_u64(&g_gs_take_long_us)} freeze-seal-waits=${stdatomic.load_u64(&g_gs_freeze_waits)}'
	for k, n in gs_step_names {
		if n == '-' {
			continue
		}
		out += ' ${n}=${stdatomic.load_u64(&g_gs_us[k])}/${stdatomic.load_u64(&g_gs_long_n[k])}/${stdatomic.load_u64(&g_gs_long_us[k])}'
	}
	out += ' (us/over-1ms-count/over-1ms-us) ns:'
	for k, n in gs_step_names {
		if n == '-' {
			continue
		}
		out += ' ${n}=${stdatomic.load_u64(&g_gs_ns[k])}'
	}
	return out
}

const p2b_step_names = ['frame-put', 'release-pre', 'gc-wait', 'tail', 'lead-gather', 'lead-lock',
	'lead-unlock', 'lead-lio', 'lead-pipe', 'lead-sync', 'lead-answer', 'gc-wait-other']

// p2b_add — cx-platform-store#213 B: step `k` of a laned commit, ns
@[inline]
fn p2b_add(k int, t u64) u64 {
	n := time.sys_mono_now()
	stdatomic.add_u64(&g_p2b_ns[k], int(n - t))
	return n
}

// p2b_tail — one reading of `ns` into a 100 ns bucket histogram and its max
fn p2b_tail(mut h [4097]u64, mx &u64, ns u64) {
	b := if ns / 100 < 4096 { int(ns / 100) } else { 4096 }
	stdatomic.add_u64(&h[b], 1)
	if ns > stdatomic.load_u64(mx) {
		stdatomic.store_u64(mx, ns)
	}
}

// p2b_pct — the bucket (ns, its upper edge) at quantile `q` of `h`, and the readings
fn p2b_pct(h [4097]u64, q f64) (u64, u64) {
	mut n := u64(0)
	for i in 0 .. 4097 {
		n += stdatomic.load_u64(&h[i])
	}
	if n == 0 {
		return 0, 0
	}
	want := u64(f64(n) * q)
	mut c := u64(0)
	for i in 0 .. 4097 {
		c += stdatomic.load_u64(&h[i])
		if c > want {
			return u64(i + 1) * 100, n
		}
	}
	return 409700, n
}

// store_p2b_steps_line — cx-platform-store#213 B: a laned commit's steps, ns a commit
fn store_p2b_steps_line() string {
	c := stdatomic.load_u64(&g_p2b_n)
	d := if c > 0 { f64(c) } else { 1.0 }
	mut out := 'p2b-steps commits=${c} bg1=${stdatomic.load_u64(&g_p2b_b1)} settles=${stdatomic.load_u64(&g_p2b_settles)}'
	for k, n in p2b_step_names {
		out += ' ${n}=${f64(stdatomic.load_u64(&g_p2b_ns[k])) / d:.0f}'
	}
	l50, ln := p2b_pct(g_p2b_lat, 0.5)
	l99, _ := p2b_pct(g_p2b_lat, 0.99)
	l999, _ := p2b_pct(g_p2b_lat, 0.999)
	h50, hn := p2b_pct(g_p2b_hold, 0.5)
	h999, _ := p2b_pct(g_p2b_hold, 0.999)
	out += ' tail: commit n=${ln} p50<=${l50} p99<=${l99} p99.9<=${l999} max=${stdatomic.load_u64(&g_p2b_lat_max)}; flusher holds n=${hn} p50<=${h50} p99.9<=${h999} max=${stdatomic.load_u64(&g_p2b_hold_max)}'
	return out + ' (ns a commit)' + store_213b_seal_now_line()
}

// store_wl_steps_line — the append hold's steps, us an append
fn store_wl_steps_line(appends u64) string {
	a := if appends > 0 { f64(appends) } else { 1.0 }
	names := ['load', 'memo-puts+checks', 'refresh+payload-put', 'entry-build', 'entry-put', 'aliases', 'tail-to-release']
	mut out := 'wl-steps holds=${stdatomic.load_u64(&g_wl_step_holds)} loads-no-pre=${stdatomic.load_u64(&g_wl_step_nopre)} spec-misses=${stdatomic.load_u64(&g_wl_step_miss)}'
	mut sum := 0.0
	for k, n in names {
		v := f64(stdatomic.load_u64(&g_wl_step_ns[k])) / a
		sum += v
		out += ' ${n}=${v:.2f}'
	}
	o := cxstore.olprobe_counts()
	return out + ' sum-us-per-append=${sum:.2f} olp-packs-held=${o.packs_held} olp-probes=${o.probes} olp-filter-passes=${o.passes} olp-index-searches=${o.searches} olp-answers-taken=${o.taken} olp-g-stale-reprobes=${o.stale} put-ul-pack-probes=${o.ul_probes} put-ul-pack-probes-per-append=${f64(o.ul_probes) / a:.2f} put-ul-filter-passes=${o.ul_passes} put-ul-index-searches=${o.ul_searches} olp-index-blocks-read=${o.blk_off} put-ul-index-blocks-read=${o.blk_ul} olp-drains=${o.drains} olp-map-entries-max=${o.map_max_n} olp-map-bytes-max=${o.map_max_b} olp-map-full=${o.map_full}'
}

// store_wl_stats_line — the CX_COLD_STATS line of the store write lock
fn store_wl_stats_line(appends u64) string {
	a := if appends > 0 { f64(appends) } else { 1.0 }
	tk := stdatomic.load_u64(&g_store_wl_takes)
	dt := if tk > 0 { f64(tk) } else { 1.0 }
	hold := f64(stdatomic.load_u64(&g_store_wl_hold_us))
	wt := stdatomic.load_u64(&g_wl_wait_takes)
	sn := stdatomic.load_u64(&g_wl_ho_spin_n)
	wn := stdatomic.load_u64(&g_wl_ho_wake_n)
	sns := f64(stdatomic.load_u64(&g_wl_ho_spin_ns))
	wns := f64(stdatomic.load_u64(&g_wl_ho_wake_ns))
	ho := (sns + wns) / 1000.0
	return 'wl-stats appends=${appends} takes=${tk} gc-takes=${stdatomic.load_u64(&g_store_wl_gc_takes)} takes-per-append=${f64(tk) / a:.2f} hold-us-per-take=${hold / dt:.2f} hold-us-per-append=${hold / a:.2f} hold-max-us=${stdatomic.load_u64(&g_wl_hold_max_us)} wait-takes=${wt} wait-us-per-wait-take=${f64(stdatomic.load_u64(&g_wl_wait_ns)) / (if wt > 0 { f64(wt) } else { 1.0 }):.1f} handover-spin=${sn} handover-spin-us-mean=${sns / 1000.0 / (if sn > 0 { f64(sn) } else { 1.0 }):.2f} handover-woken=${wn} handover-woken-us-mean=${wns / 1000.0 / (if wn > 0 { f64(wn) } else { 1.0 }):.2f} handover-us-per-append=${ho / a:.2f} lock-us-per-append=${(hold + ho) / a:.2f} holds-over-1ms=${stdatomic.load_u64(&g_wl_long_n)} holds-over-1ms-us=${stdatomic.load_u64(&g_wl_long_us)} holds-over-1ms-us-per-append=${f64(stdatomic.load_u64(&g_wl_long_us)) / a:.2f} jrnlock-lost-tries=${stdatomic.load_u64(&g_jl_lost_tries)}'
}

fn store_wl_takes() u64 {
	return stdatomic.load_u64(&g_store_wl_takes)
}

@[inline]
fn store_wl_taken(mut ms MemStore) {
	stdatomic.add_u64(&g_store_wl_takes, 1)
	stdatomic.add_u64(&g_store_wl_held, 1)
	ms.lock_t0 = time.sys_mono_now()
}

fn store_lock_enter(mut ms MemStore) {
	if ms.op_lock == unsafe { nil } {
		return
	}
	tid := cap_thread_id()
	if ms.lock_owner == tid && ms.lock_depth > 0 {
		ms.lock_depth++
		g_sfr_locked++
		return
	}
	// cx-platform-store#67: neither the macOS nor the glibc mutex hands a
	// released lock to a waiter, so a thread that takes it again at once (a
	// voter applying a backlog entry by entry) kept a request thread (the
	// wire's `aliases`, an ownership move's attach) waiting past its reply
	// budget. The thread that released it last, finding another waiting, lets
	// that one take it first — at most 5 ms, so a waiter that is gone costs
	// little
	if stdatomic.load_u64(&ms.lock_last) == tid && stdatomic.load_u64(&ms.lock_waiters) > 0 {
		until := time.sys_mono_now() + 5_000_000
		for stdatomic.load_u64(&ms.lock_last) == tid && stdatomic.load_u64(&ms.lock_waiters) > 0
			&& time.sys_mono_now() < until {
			time.sleep(20 * time.microsecond)
		}
	}
	// cx-private#2037 (W1 at 64 writers, W2): the lock is held for a few
	// microseconds at a time and wanted by many threads, and behind the plain
	// mutex each release woke one sleeper — the lock stood free for that
	// thread's wake-up (W2: busy 63 % of the time, thirty of 64 writers
	// waiting for it). The takers hold a JrnLock: one waiter is awake and
	// trying when the lock is released; behind a holder that outlasts the
	// trying budget (a commit's write, a checkpoint's adopt) it sleeps and is
	// woken by the release.
	mut lk := store_op_jl(mut ms)
	t_ask := if g_wl_stat { time.sys_mono_now() } else { u64(0) }
	stdatomic.add_u64(&ms.lock_waiters, 1)
	lk.@lock()
	stdatomic.sub_u64(&ms.lock_waiters, 1)
	ms.lock_owner = tid
	ms.lock_depth = 1
	g_sfr_locked++
	store_wl_taken(mut ms)
	if g_wl_stat {
		ms.lock_ra0 = C.__builtin_return_address(0)
		ms.lock_ra1 = C.__builtin_return_address(1)
		store_wl_stat_take(ms, lk, t_ask)
	}
}

// store_op_jl — the JrnLock a store's op-lock takers hold, made once under
// the store's `op_lock` mutex (which marks a store that has an op-lock and
// guards nothing else).
@[inline]
fn store_op_jl(mut ms MemStore) &JrnLock {
	if ms.op_jl != unsafe { nil } {
		return ms.op_jl
	}
	mut m := ms.op_lock
	m.@lock()
	if ms.op_jl == unsafe { nil } {
		ms.op_jl = new_jrn_lock()
	}
	m.unlock()
	return ms.op_jl
}


// store_try_enter is the non-blocking twin (the #74 single-owner guard):
// false = another thread holds the lock.
fn store_try_enter(mut ms MemStore) bool {
	if ms.op_lock == unsafe { nil } {
		return true
	}
	tid := cap_thread_id()
	if ms.lock_owner == tid && ms.lock_depth > 0 {
		ms.lock_depth++
		g_sfr_locked++
		return true
	}
	mut lk := store_op_jl(mut ms)
	if !lk.try_lock() {
		return false
	}
	ms.lock_owner = tid
	ms.lock_depth = 1
	g_sfr_locked++
	store_wl_taken(mut ms)
	if g_wl_stat {
		ms.lock_ra0 = C.__builtin_return_address(0)
		ms.lock_ra1 = C.__builtin_return_address(1)
	}
	return true
}

fn store_lock_exit(mut ms MemStore) {
	if ms.op_lock == unsafe { nil } {
		return
	}
	g_sfr_locked--
	if ms.lock_depth > 1 {
		ms.lock_depth--
		return
	}
	// cx-platform-store#197 P5: a finished background seal is adopted at the op's end, where
	// its commit syncs nothing on this thread
	store_jrun_op_adopt(mut ms)
	// store.md §6.9: the stored full-text Index follows each write before the
	// store is released (store_ft_index_follow — cx-platform-store#55)
	if ms.ft_ix != unsafe { nil } {
		store_ft_index_follow(mut ms)
	}
	// store.md §6.5: the declared range indexes likewise follow every write
	// (store_range_write_follow — cx-platform-store#65)
	if ms.range_ix != unsafe { nil } {
		store_range_write_follow(mut ms)
	}
	store_follow_done(mut ms)
	t_rel := time.sys_mono_now()
	held_us := (t_rel - ms.lock_t0) / 1000
	stdatomic.add_u64(&g_store_wl_hold_us, int(held_us))
	stdatomic.sub_u64(&g_store_wl_held, 1)
	ms.lock_depth = 0
	ms.lock_owner = 0
	stdatomic.store_u64(&ms.lock_last, cap_thread_id())
	if g_wl_stat {
		if held_us > stdatomic.load_u64(&g_wl_hold_max_us) {
			stdatomic.store_u64(&g_wl_hold_max_us, held_us)
		}
		if ms.wl_mark > 0 {
			stdatomic.add_u64(&g_wl_step_ns[6], int((t_rel - ms.wl_mark) / 1000))
			ms.wl_mark = 0
		}
		if ms.ap_take > 0 {
			ap_exit(mut ms, t_rel)
		}
		if held_us > 1000 {
			stdatomic.add_u64(&g_wl_long_n, 1)
			stdatomic.add_u64(&g_wl_long_us, int(held_us))
		}
		stdatomic.store_u64(&ms.lock_rel, t_rel)
		store_wl_site_add(ms.lock_ra0, ms.lock_ra1, held_us)
	}
	post := ms.post_unlock
	if post.len > 0 {
		ms.post_unlock = []fn (){}
	}
	mut lk := store_op_jl(mut ms)
	lk.unlock()
	// P24X: what the holder queued for after its hold
	for f in post {
		f()
	}
}

// store_post_unlock — `f` runs once the store lock is let go by its holder
// (at once on a store with no lock, or when none is held)
fn store_post_unlock(mut ms MemStore, f fn ()) {
	if ms.op_lock == unsafe { nil } || ms.lock_depth == 0 {
		f()
		return
	}
	ms.post_unlock << f
}

// store_swap_read_view exchanges the complete READ view (docs + refs +
// object layers + erasure + feed lineage) between two MemStore instances —
// stream 7 (F1, #714 item 1): a read-only local handle is a PRIVATE SNAPSHOT
// view (store_open_shared_or_conflict), so freshness is re-TAKEN, never
// merged: the caller opens a scratch read-only handle at the same URL
// (through the normal capability-gated open path), swaps views, and closes
// the scratch — which walks away with the OLD view and releases it through
// the ordinary close path. Both directions swap so no resource is orphaned.
// The flush/watermark bookkeeping is NOT swapped: a read-only handle never
// flushes, and the scratch is closed immediately. feed lineage swaps WITH
// the view (a cursor bound to the old boot token refuses loudly — CXER5020
// — never silently serves a divergent view).
fn store_swap_read_view(mut a MemStore, mut b MemStore) {
	mut tm_docs := a.docs.move()
	a.docs = b.docs.move()
	b.docs = tm_docs.move()
	tm_doc_order := a.doc_order
	a.doc_order = b.doc_order
	b.doc_order = tm_doc_order
	store_order_moved(mut a)
	store_order_moved(mut b)
	mut tm_blob := a.blob_kind.move()
	a.blob_kind = b.blob_kind.move()
	b.blob_kind = tm_blob.move()
	mut tm_aliases := a.aliases.move()
	a.aliases = b.aliases.move()
	b.aliases = tm_aliases.move()
	// cx-platform-store#185: each side's group deleted sets are read again from its aliases
	a.grp_del = map[string]&GrpDelSet{}
	b.grp_del = map[string]&GrpDelSet{}
	tm_alias_order := a.alias_order
	a.alias_order = b.alias_order
	b.alias_order = tm_alias_order
	tm_cold := a.cold
	a.cold = b.cold
	b.cold = tm_cold
	tm_unheaded := a.cold_unheaded
	a.cold_unheaded = b.cold_unheaded
	b.cold_unheaded = tm_unheaded
	mut tm_cold_dead := a.cold_dead.move()
	a.cold_dead = b.cold_dead.move()
	b.cold_dead = tm_cold_dead.move()
	mut tm_cold_adead := a.cold_alias_dead.move()
	a.cold_alias_dead = b.cold_alias_dead.move()
	b.cold_alias_dead = tm_cold_adead.move()
	tm_sink := a.obj_sink
	a.obj_sink = b.obj_sink
	b.obj_sink = tm_sink
	mut tm_roots := a.obj_roots.move()
	a.obj_roots = b.obj_roots.move()
	b.obj_roots = tm_roots.move()
	mut tm_cache := a.obj_cache.move()
	a.obj_cache = b.obj_cache.move()
	b.obj_cache = tm_cache.move()
	tm_pack := a.obj_pack
	a.obj_pack = b.obj_pack
	b.obj_pack = tm_pack
	tm_backend := a.obj_backend
	a.obj_backend = b.obj_backend
	b.obj_backend = tm_backend
	mut tm_erased := a.erased.move()
	a.erased = b.erased.move()
	b.erased = tm_erased.move()
	tm_erased_order := a.erased_order
	a.erased_order = b.erased_order
	b.erased_order = tm_erased_order
	mut tm_erased_roots := a.erased_roots.move()
	a.erased_roots = b.erased_roots.move()
	b.erased_roots = tm_erased_roots.move()
	mut tm_names_lazy := a.names_lazy.move()
	a.names_lazy = b.names_lazy.move()
	b.names_lazy = tm_names_lazy.move()
	tm_names_lazy_order := a.names_lazy_order
	a.names_lazy_order = b.names_lazy_order
	b.names_lazy_order = tm_names_lazy_order
	mut tm_names_known := a.names_lazy_known.move()
	a.names_lazy_known = b.names_lazy_known.move()
	b.names_lazy_known = tm_names_known.move()
	mut tm_erased_lazy := a.erased_lazy.move()
	a.erased_lazy = b.erased_lazy.move()
	b.erased_lazy = tm_erased_lazy.move()
	tm_erased_dirty := a.erased_dirty
	a.erased_dirty = b.erased_dirty
	b.erased_dirty = tm_erased_dirty
	mut tm_erased_man := a.erased_manifested.move()
	a.erased_manifested = b.erased_manifested.move()
	b.erased_manifested = tm_erased_man.move()
	tm_advances := a.advances
	a.advances = b.advances
	b.advances = tm_advances
	mut tm_adv_pos := a.adv_pos.move()
	a.adv_pos = b.adv_pos.move()
	b.adv_pos = tm_adv_pos.move()
	// FL-1: the retention floors travel with the read view; the sidecar
	// bookkeeping (lineage_path/active/records) stays with each handle's
	// own writability.
	mut tm_adv_floor := a.adv_floor.move()
	a.adv_floor = b.adv_floor.move()
	b.adv_floor = tm_adv_floor.move()
	mut tm_adv_refs := a.adv_refs.move()
	a.adv_refs = b.adv_refs.move()
	b.adv_refs = tm_adv_refs.move()
	tm_boot := a.feed_boot
	a.feed_boot = b.feed_boot
	b.feed_boot = tm_boot
	tm_lin := a.lin_cold
	a.lin_cold = b.lin_cold
	b.lin_cold = tm_lin
	tm_logrec := a.log_records
	a.log_records = b.log_records
	b.log_records = tm_logrec
	tm_refs_delta := a.refs_delta
	a.refs_delta = b.refs_delta
	b.refs_delta = tm_refs_delta
	tm_lazy := a.lazy_objects
	a.lazy_objects = b.lazy_objects
	b.lazy_objects = tm_lazy
	// a table document's columns are kept by key: they are the view's (area A3)
	mut tm_tcd := a.tc_digest.move()
	a.tc_digest = b.tc_digest.move()
	b.tc_digest = tm_tcd.move()
	mut tm_tcw := a.tc_whole.move()
	a.tc_whole = b.tc_whole.move()
	b.tc_whole = tm_tcw.move()
	mut tm_tcm := a.tc_mem.move()
	a.tc_mem = b.tc_mem.move()
	b.tc_mem = tm_tcm.move()
	tm_tcl := a.tc_loaded
	a.tc_loaded = b.tc_loaded
	b.tc_loaded = tm_tcl
	// the same keys in the same order may be other documents (cx-platform-store#111 S5)
	store_view_replaced(mut a)
	store_view_replaced(mut b)
}

const store_err_open_conflict = 'cx-err:CXER1143' // E_STORE_OPEN_CONFLICT

// store_open_shared_or_conflict implements #628 same-root sharing for a
// WRITABLE local-filesystem open: a root already open writable in-process
// returns a second handle over the SAME live MemStore (two independent
// writers on one root collide on segment numbering — the second flush
// clobbers the first's segment file — so a shared live view is the only
// sound multi-handle shape; ruling (a)). A live root whose at-rest options
// differ refuses loudly. Returns none to proceed with a fresh MemStore
// (first open, or read-only opens — which keep snapshot semantics: they
// never write, so a private view is safe and cheaper).
fn store_open_shared_or_conflict(backend string, root string, read_only bool, fp string) ?cx.Node {
	if read_only {
		return none
	}
	if live := store_find_shared(backend, root, fp) {
		id := store_register(live)
		return store_handle_element(id, live)
	}
	if store_share_conflict(backend, root, fp) {
		return mk_err(store_err_open_conflict,
			'E_STORE_OPEN_CONFLICT: ${root} is already open WRITABLE in-process with different at-rest options — close it first or match the open options')
	}
	return none
}

// ── value helpers ────────────────────────────────────────────────────

pub fn store_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn store_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

fn store_int(i i64) cx.Node {
	return cx.mk_int(i)
}

// store_load_open_err maps a store load's error to the open's error — the
// s3 open and the remote subtree open alike (cx-platform-store#114). #213:
// an auth-rejected / transport-failed manifest read is a credentials /
// connectivity problem, never integrity corruption and never a silently-empty
// store.
fn store_load_open_err(msg string) cx.Node {
	if msg.contains('auth rejected') {
		return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: ${msg}')
	}
	if msg.contains('transport failure') {
		return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${msg}')
	}
	return mk_err('cx-err:CXER1120', 'E_STORE_INTEGRITY_MISMATCH: ${msg}')
}

// store_open_integrity_err is the open's own integrity refusal before any
// store exists (a stated model / encoding contradicting the on-disk marker, an
// encrypted s3 store's KEK that does not resolve): no store is in scope, so
// no recorded fetch can be asked (cx-platform-store#125: a listed no-store
// site of the source check).
fn store_open_integrity_err(msg string) cx.Node {
	return mk_err('cx-err:CXER1120', msg)
}

fn store_null() cx.Node {
	return cx.mk_null()
}

// store_empty is the absence channel: the empty node-set / empty sequence
// (`code.md` §9.1.2). An alias that does not resolve is "nothing here" — a
// pure, in-memory, optional structural lookup found nothing — absence, NOT a
// `null` value (the §9.1.2.1 no-conflation guard). The caller extracts the
// hash with `[?else]` (getOrElse). SAP C1. (Side-effect unit-null returns —
// set-alias / close — are successful no-payload returns, §9.1.2.1 rule 2b, and
// KEEP `store_null`.)
fn store_empty() cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: []
	})
}

// store_put_doc_wire — put-doc / put-doc-text on a cx-store+xsp:// client is ONE exchange: the
// daemon's docs-put (put-docs of this one document on its mount, all or nothing, its refusal
// verbatim), never the object wire's push_doc (objects-have, objects-put, refs-set: three
// exchanges and three turns on the daemon's lock a write; cx-platform-store#59 / #60). The key
// is the document's address either way; an answer naming another key is an integrity refusal.
// none: not an xsp store wire, or the degenerate `document` model (push_doc stores its one raw
// object) — the caller's object-wire path answers.
fn store_put_doc_wire(ms &MemStore, args []cx.Node, doc cx.Node, hash string) ?cx.Node {
	owc := store_objwire_client(ms) or { return none }
	if owc.transport !is XspObjWireTransport || ms.model == 'document' || !doc.is_element() {
		return none
	}
	permit := args.len > 2 && errs_permitted_node(args[2])
	r := store_put_docs_remote(ms, args, [doc], [''], permit)
	if is_err_value(r) {
		return r
	}
	keys := store_seq_items(r)
	if keys.len != 1 || sw_scalar(keys[0]) != hash {
		return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: docs-put on ${ms.url} answered ${render_canonical(r)} for ${hash}')
	}
	return store_str(hash)
}

pub fn store_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  code.seq_marker_name
		items: items
	})
}

// store_blob_value — the value get-blob answers for a blob's octets: a string
// when they are UTF-8 (text, CX code — the common opaque document), a bytes
// value otherwise (an image, a PDF) — never a string holding invalid UTF-8.
// One key holds one octet sequence however it was put (content addressing
// dedups a string and a bytes value of the same octets), so the octets decide
// the kind (cx-platform-store#13, store.md §4).
fn store_blob_value(raw string) cx.Node {
	b := raw.bytes()
	if code.utf8_validate(b) {
		return store_str(raw)
	}
	return code.bytes_node(b)
}

fn store_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_string() {
			return v.string_value()
		}
	}
	code.note_operand_fault('store', 'store-', 'string', n)
	return none
}

// store_addr_shape_err validates a doc/blob KEY argument at the verb
// boundary (store.md §11: the primary key is the self-describing tagged
// address; I1 stream 19 L32, #691 §10). Bare hex (CXER0130), an unknown
// algorithm (CXER0131), and a malformed digest (CXER0132) are typed
// refusals — never routed to the not-found channel, which would make a
// mistyped address indistinguishable from an absent document.
fn store_addr_shape_err(key string) ?cx.Node {
	cx.cx_parse_tagged_address(key) or {
		msg := err.msg()
		ecode := if msg.contains('CXER0131') {
			'cx-err:CXER0131'
		} else if msg.contains('CXER0132') {
			'cx-err:CXER0132'
		} else {
			'cx-err:CXER0130'
		}
		return mk_err(ecode, 'E_STORE_ADDRESS_INVALID: ${msg}')
	}
	return none
}

// store_handle_of reads the integer Store handle off a `[store handle=N …]`
// element returned by open / open-opts.
pub fn store_handle_of(n cx.Node) ?int {
	// a shaped record list is no handle — and reading it as an element would build every
	// record's node (cx-platform-store#93: a planar query's column sources ride its bindings,
	// and each binding is asked whether it is a store; 70 % of q1's time at 1M was this)
	if _ := n.shaped_record_list() {
		return none
	}
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == 'handle' {
				return cx.scalar_value_str_public(a.value).int()
			}
		}
	}
	return none
}

// StoreStats is the live backend-introspection surface the service tier's metrics
// plane scrapes (the #105 §7 storage-seam metrics hook). Phase 2 populates it
// from the embedded backend; a Phase-3 backend (S3 / network metadata service)
// provides its own via the same shape. Only truthfully-tracked counters appear —
// series the backend does not yet instrument (dedup ratio, ref-log length,
// compaction events) are ABSENT by design (no fabricated zeros; spec Appendix F.1).
pub struct StoreStats {
pub:
	backend   string // the mount's backend kind (mem/file/cxpack/…)
	doc_count int    // unique content hashes currently held (master-index size)
	// #129-D object-graph introspection — populated ONLY for the content-addressed
	// backend (cxpack). has_object_graph gates the object/dedup series so the flat
	// backends (mem/file), which have no object graph, emit no fabricated
	// zeros (Appendix F.1). object_count is the distinct content-addressed objects
	// physically held; logical_objects is what the live docs WOULD occupy with no
	// subtree sharing, and distinct_objects the unique objects they actually
	// resolve to — logical/distinct is the dedup ratio.
	has_object_graph bool
	object_count     int
	logical_objects  i64
	distinct_objects int
}

// store_mount_stats returns live stats for a LOCAL store handle. Returns none for
// a remote-backed mount (s3/http/cx-store): the doc count is not known locally
// and a per-scrape network round-trip would be wrong — callers omit the series
// rather than fabricate it. The read is taken under the store's op-lock so it is
// consistent against a concurrent mutation.
pub fn store_mount_stats(handle cx.Node) ?StoreStats {
	id := store_handle_of(handle)?
	mut ms := store_lookup(id)?
	if ms.remote != unsafe { nil } {
		return none
	}
	// #628: owner-tracked reentrant acquisition (a raw @lock() self-deadlocks
	// against the mutation/read funnels on the same thread).
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	// doc_order is the unique-doc list for BOTH the docs-map backends and the
	// object-graph backend (where docs is empty), so it is the correct count.
	count := store_root_count(ms)
	mut stats := StoreStats{
		backend:   ms.backend
		doc_count: count
	}
	if store_objgraph_active(ms) {
		stats = store_objgraph_stats(mut ms, count)
	}
	return stats
}

// store_objgraph_stats builds the object-graph introspection for a cxpack mount,
// reusing the cached dedup walk when the (doc_count, object_count) fingerprint is
// unchanged since the last computation. Caller holds the op-lock.
fn store_objgraph_stats(mut ms MemStore, doc_count int) StoreStats {
	// Distinct-object count: the durable backend's when there is one (the lazy disk
	// backends do not slurp every object into the sink), else the in-memory sink.
	// RULED: UOM-1 — the pack backend carries its durable substrate in obj_pack
	// (not obj_backend); counting the live sink there under-reported the
	// physically-held objects (durable + staged) relative to every other
	// object substrate for the same docs — a substrate-consistency defect
	// (mem/opk answered 28 where pack answered a sink remnant). The durable
	// count is the documented meaning of object_count ("distinct
	// content-addressed objects physically held").
	object_count := if be := ms.obj_backend {
		be.object_count()
	} else if ms.obj_pack != unsafe { nil } {
		ms.obj_pack.object_count()
	} else {
		ms.obj_sink.len()
	}
	if ms.graph_stats_docs != doc_count || ms.graph_stats_objects != object_count {
		// fingerprint moved → recompute the dedup walk over the live doc roots.
		mut roots := [][]u8{cap: doc_count}
		for k in store_root_keys(ms) {
			if r := store_root(ms, k) {
				roots << r
			}
		}
		getter := store_graph_getter(ms)
		logical, distinct := cxstore.object_graph_stats(getter, roots)
		ms.graph_logical = logical
		ms.graph_distinct = distinct
		ms.graph_stats_docs = doc_count
		ms.graph_stats_objects = object_count
	}
	return StoreStats{
		backend:          ms.backend
		doc_count:        doc_count
		has_object_graph: true
		object_count:     object_count
		logical_objects:  ms.graph_logical
		distinct_objects: ms.graph_distinct
	}
}

const store_closed_msg = 'E_STORE_CLOSED: operation on a closed Store'

// store_err_handle_race — concurrent access to one shared Store handle (#74
// Defect 2). A Store is single-owner; `[par]` over a shared handle is
// unsupported. Mirrors net's handle-race contract: shard (use separate
// handles per worker) for parallelism.
const store_err_handle_race = 'cx-err:CXER1140' // E_STORE_HANDLE_RACE

// store_for_guard resolves a Store argument to its live MemStore for the
// concurrency guard, WITHOUT the open/closed check (the inner op produces the
// precise CXER for an invalid/closed handle). Returns none when the arg is not
// a resolvable Store handle, so the wrapper falls through to the inner op.
fn store_for_guard(arg cx.Node) ?&MemStore {
	id := store_handle_of(arg)?
	return store_lookup(id)
}

// store_get_open resolves a Store argument to its live MemStore. On
// success returns `(store, _, true)`. On failure returns
// `(_, err_node, false)` where err_node is the spec error: CXER0100 for
// an invalid handle, CXER1130 for a closed Store.
fn store_get_open(arg cx.Node) (&MemStore, cx.Node, bool) {
	id := store_handle_of(arg) or {
		return unsafe { nil }, mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: expected a Store element'), false
	}
	if store_id_closed(id) {
		return unsafe { nil }, mk_err('cx-err:CXER1130', store_closed_msg), false
	}
	ms := store_lookup(id) or {
		return unsafe { nil }, mk_err('cx-err:CXER0100',
			'E_OPERAND_KIND: unknown Store handle ${id}'), false
	}
	if !ms.is_open {
		return unsafe { nil }, mk_err('cx-err:CXER1130', store_closed_msg), false
	}
	return ms, store_null(), true
}

// store_doc_hash computes the content identity of a doc node: SHA-256 of
// its strict canonical bytes (lowercase hex), via the Layer-1 text hash.
pub fn store_doc_hash(doc cx.Node) !string {
	return cx.cx_text_hash(render_canonical(doc))!
}

fn store_url_scheme(url string) string {
	if idx := url.index('://') {
		return url[..idx]
	}
	if ci := url.index(':') {
		return url[..ci]
	}
	return ''
}

// store_file_detect sniffs an existing `file` store's on-disk form for
// self-describing reopen (#129 PR-G / spec §3): the marker present at the root
// identifies the (model, framing) the store was created with, so a bare `file://`
// reopen of a legacy flat store re-opens AS document rather than overlaying a new
// subtree store. Returns ('', '') for a new/empty path (the caller then uses the
// URI's requested model + framing). Checked subtree-first since a subtree store
// never writes the flat `.cxstore-index`.
fn store_file_detect(root string) (string, string) {
	if os.exists(os.join_path(root, cxpack_manifest)) {
		return 'subtree', 'pack'
	}
	if os.exists(os.join_path(root, cxobj_manifest)) {
		return 'subtree', 'object-per-key'
	}
	if os.exists(os.join_path(root, store_index_name)) {
		return 'document', 'flat'
	}
	return '', ''
}

// ── open ─────────────────────────────────────────────────────────────

// store_normalize_uri splits a canonical-URI form into its base URL, query
// parameters, and `model` prefix. The grammar is `[document+|subtree+]<scheme>://
// <loc>[?k=v&…]` (memory project_cxstore_url_and_surface_design). It is additive:
// a URL with neither a `model+` prefix nor a `?query` returns `(url, {}, '')`
// unchanged, so existing backends are unaffected. Subtree is the default and
// elided; `document+` is required to name the document model in the URI.
fn store_normalize_uri(url string) (string, map[string]string, string) {
	mut base := url
	mut model := ''
	if base.starts_with('document+') {
		model = 'document'
		base = base['document+'.len..]
	} else if base.starts_with('subtree+') {
		model = 'subtree'
		base = base['subtree+'.len..]
	}
	mut qparams := map[string]string{}
	if qi := base.index('?') {
		query := base[qi + 1..]
		base = base[..qi]
		for pair in query.split('&') {
			if pair == '' {
				continue
			}
			if eq := pair.index('=') {
				qparams[pair[..eq]] = pair[eq + 1..]
			} else {
				qparams[pair] = ''
			}
		}
	}
	return base, qparams, model
}

// store_open_columnar dispatches the columnar (Parquet / Arrow-IPC) encoding
// (#129 D5 / #76; spec/03-approved/misc/cxstore_columnar_backend.md). Columnar is a
// GATED substrate (`-d cxstore_columnar`, libcx_arrow + libparquet via the
// `arrow` module): without the flag it errors honestly. The capability gate is
// applied FIRST (deny-by-default) so an ungranted caller learns nothing about
// whether the Arrow build is present (§7.1).
fn store_open_columnar(base_url string, compression string, encoding string, read_only bool, model_prefix string, auth map[string]string, qparams map[string]string) cx.Node {
	scheme := store_url_scheme(base_url)
	// §2: columnar is inherently the document model — `document+` is REQUIRED.
	// A bare (subtree-default) `…?encoding=parquet` is a hard error: subtree +
	// columnar are incompatible (there is no object graph to share).
	if model_prefix == 'subtree' || (model_prefix == '' && auth['model'] != 'document') {
		return mk_err('cx-err:CXER1100',
			'E_STORE_UNRESOLVED_BACKEND: columnar encoding requires the document model — use `document+${base_url}?encoding=${encoding}` (subtree + columnar are incompatible) in ${base_url}')
	}
	codec := if compression != '' {
		compression
	} else {
		qparams['compression']
	}
	// Capability gate first (deny-by-default; §7.1). file ⇒ read/write; s3 ⇒ net.
	cap := match scheme {
		's3' {
			'net'
		}
		else {
			if read_only { 'read' } else { 'write' }
		}
	}

	if d := cap_guard(cap, 'store open ${base_url}') {
		return d
	}
	// a `file://` store is a filesystem effect: its root is the candidate the
	// granted read / write roots judge (RULED: 1061-a (5)).
	if scheme == 'file' {
		if d := caps_path_guard(cap, store_path_from_url(base_url)) {
			return d
		}
	}
	// G3-Q3=a: a declared `?schema=<path>` (or [opts schema=]) pins + validates the
	// table. Resolve + read it here (the open already holds the capability); the
	// schema TEXT is threaded into the backend and checked on every put.
	mut schema_text := ''
	schema_ref := if qparams['schema'] != '' { qparams['schema'] } else { auth['schema'] }
	if schema_ref != '' {
		p := if schema_ref.starts_with('file://') {
			store_path_from_url(schema_ref)
		} else {
			schema_ref
		}
		// #206.1: reading the local ?schema= file is a filesystem effect distinct
		// from the substrate's own gate (an s3 columnar store gated only `net` would
		// otherwise read a local file with no `read` grant). Gate it explicitly.
		if d := cap_guard('read', 'store open ?schema=${p}') {
			return d
		}
		if d := caps_path_guard('read', p) {
			return d
		}
		schema_text = os.read_file(p) or {
			return mk_err('cx-err:CXER1100',
				'E_STORE_UNRESOLVED_BACKEND: cannot read ?schema= file ${p}: ${err.msg()}')
		}
	}
	$if cxstore_columnar ? {
		match scheme {
			'file' {
				path := store_path_from_url(base_url)
				if path == '' {
					return mk_err('cx-err:CXER1100',
						'E_STORE_UNRESOLVED_BACKEND: malformed file URL ${base_url}')
				}
				return store_columnar_open(base_url, path, encoding, codec, read_only, schema_text)
			}
			's3' {
				return store_columnar_open_s3(base_url, encoding, codec, read_only, auth,
					schema_text)
			}
			else {
				return mk_err('cx-err:CXER1100',
					'E_STORE_UNRESOLVED_BACKEND: columnar encoding is supported on file:// and s3:// (got ${scheme}://) in ${base_url}')
			}
		}
	}
	return mk_err('cx-err:CXER1100',
		'E_STORE_UNRESOLVED_BACKEND: columnar encoding requires the Arrow build — this cx was built without it (`-d cxstore_columnar -d cx_arrow_files`); the front-door target `make columnar-cx` builds the cx that carries it (cx-columnar) for ${base_url}')
}

// store_columnar_schema_violation validates a doc against a columnar store's
// declared `?schema=` (G3-Q3=a) and returns an err value (CXER1115) when the doc
// does not conform — pinning the table's shape by REJECTING non-conformers at put
// time. Returns none when no schema is declared (inference mode) or the doc
// conforms. Reuses the cx-stdlib/validate engine (cx.validate). Backend-agnostic
// guard cheap: callers gate on ms.columnar_schema != '' before building the doc.
fn store_columnar_schema_violation(ms &MemStore, doc cx.Document) ?cx.Node {
	rep := cx.validate(doc, ms.columnar_schema, cx.ValidateOptions{}) or {
		return mk_err('cx-err:CXER1115',
			'E_STORE_SCHEMA_VIOLATION: schema load/validate error: ${err.msg()}')
	}
	if !rep.is_valid() {
		mut msgs := []string{}
		for d in rep.diagnostics {
			if d.severity == .error_severity {
				msgs << '${d.code}: ${d.message}'
			}
		}
		return mk_err('cx-err:CXER1115',
			'E_STORE_SCHEMA_VIOLATION: doc does not conform to the store\'s declared ?schema=: ${msgs.join('; ')}')
	}
	return none
}

// store_encrypt_unsupported_err is the #184 fail-closed error for an encryption
// request on a substrate that cannot seal at rest — a hard CXER1100-class error
// directing to a sealing substrate, never a silent plaintext write.
fn store_encrypt_unsupported_err(scheme string, base_url string) cx.Node {
	return mk_err('cx-err:CXER1100',
		'E_STORE_UNRESOLVED_BACKEND: encryption-at-rest (encrypt-key-id) is supported on the sealing substrates — `file://…` (pack, the default), `file://…?encoding=object-per-key`, or `s3://…` (got ${scheme}); refusing to store plaintext for ${base_url}')
}

// store_reject_unbuilt_compression fail-closes an at-rest compression request on
// a substrate whose compression path is not built (#205.2 / store.md §6.1,§10.2):
// a non-`none` value is a hard CXER1100-class error, never accepted-and-ignored.
// The columnar substrate (its own zstd path via Arrow) is handled separately and
// never reaches here. `''` (unset → the `none` default) passes.
fn store_reject_unbuilt_compression(compression string, url string) ?cx.Node {
	if compression != '' && compression != 'none' {
		return mk_err('cx-err:CXER1100',
			'E_STORE_UNRESOLVED_BACKEND: compression `${compression}` requested but the at-rest compression path is not built — only `none` is supported (store.md §6.1/§10.2); refusing to store uncompressed while claiming `${compression}` for ${url}')
	}
	return none
}

// g_store_open_lock serializes store OPENS process-wide (#628): the same-root
// sharing dedupe (store_find_shared) and the subsequent construct+register are
// otherwise not atomic — two threads opening one root concurrently would both
// miss the scan and build private stores, reintroducing the segment-collision
// data loss the sharing exists to prevent. Opens are rare (per mount/boot,
// never per op), so one process-wide open at a time costs nothing; per-op
// lookups take only the registry lock and never wait on an open.
const g_store_open_lock = &sync.Mutex(sync.new_mutex())

// store_cm_bg_opt_in — the process's collections mark on vgc's driver thread
// from the first writable open on (https://github.com/cx-home/cx-platform-store/issues/222).
fn store_cm_bg_opt_in() {
	_ = gc_set_cm_bg(true) // false and no effect off vgc
}

fn store_open_impl(url string, compression string, encoding string, read_only_arg bool, tls_verify bool, auth map[string]string) cx.Node {
	mut opl := unsafe { g_store_open_lock }
	opl.@lock()
	defer {
		opl.unlock()
	}
	// #129 D5 (columnar): canonical-URI routing for the columnar encoding. Parse a
	// `document+` model prefix and `?encoding=/?compression=/?schema=` query so the
	// G3-locked surface `document+file://…?encoding=parquet` resolves. This is
	// ADDITIVE — URLs without a `document+` prefix or `?query` are byte-identical to
	// before, so every other backend keeps its `[opts]` surface untouched (the full
	// canonical-URI scheme rename for those is the later PR-F graduation). Columnar
	// is the only backend that needs this surface today.
	base_url, qparams, model_prefix := store_normalize_uri(url)
	// #205.5: `subtree+` is NEVER written — subtree is the elided default (spec §3,
	// "subtree+ is never written"). A stated `subtree+` prefix is a hard error
	// (cutover, no dual-accept), so the one canonical spelling is the bare scheme.
	if model_prefix == 'subtree' {
		return mk_err('cx-err:CXER1100',
			'E_STORE_UNRESOLVED_BACKEND: `subtree+` is never written — subtree is the default; use the bare scheme (store.md §3) for ${url}')
	}
	// #205.4: reject query parameters that are accepted-but-unimplemented rather
	// than silently ignoring them (a caller who wrote `?cache=…`/`?wire=…` must not
	// believe it took effect). Only encoding/compression/schema are consulted.
	pre_scheme := store_url_scheme(base_url)
	// cx-platform-store#144: a scheme a store does not live on is refused first
	// (store_locations_144.v) — before its query, a capability or a build check.
	if d := store_location_refusal(pre_scheme, url) {
		return d
	}
	for k, _ in qparams {
		if k !in ['encoding', 'compression', 'schema', 'read-only'] {
			return mk_err('cx-err:CXER1100',
				'E_STORE_UNRESOLVED_BACKEND: unsupported URI query parameter `${k}` (recognized: encoding, compression, schema, read-only) in ${url}')
		}
	}
	// store.md §2.2: `?read-only=` is the URI spelling of the read-only open the
	// `read-only` open option already takes — `true` or `false`, anything else
	// refused. It was refused as an unknown parameter, so the one-writer +
	// N-read-only-readers shape (§2.4) had no URL a second process could name
	// (cx-platform-store#3; RULED: STREAM-1).
	qro := qparams['read-only'] or { '' }
	if qro != '' && qro !in ['true', 'false'] {
		return mk_err('cx-err:CXER1100',
			'E_STORE_UNRESOLVED_BACKEND: read-only=${qro} is not true or false in ${url}')
	}
	read_only := read_only_arg || qro == 'true'
	// https://github.com/cx-home/cx-platform-store/issues/222: a writable store's
	// commits never wait a collection's concurrent mark — the process's
	// collections run their middle on vgc's driver thread (gc_set_cm_bg,
	// https://github.com/cx-home/v/issues/141 S2), so the committing thread that
	// trips a cycle gives it back at the first stop's resume. Off by default in
	// V; a store that writes turns it on for its process, once.
	if !read_only {
		store_cm_bg_opt_in()
	}
	mut col_encoding := encoding
	if col_encoding == '' {
		col_encoding = qparams['encoding']
	}
	if col_encoding == 'parquet' || col_encoding == 'arrow-ipc' {
		return store_open_columnar(base_url, compression, col_encoding, read_only, model_prefix,
			auth, qparams)
	}
	// Canonical-URI routing (#129 PR-G): the scheme is read off the model-stripped
	// base_url, so `document+<substrate>://` resolves to its substrate. `document+`
	// (or the legacy `[opts model=document]`) selects the degenerate document model;
	// subtree is the default. `?encoding=` (or the `encoding` opt) names the at-rest
	// framing within a substrate.
	doc_model := model_prefix == 'document' || auth['model'] == 'document'
	framing := if col_encoding != '' { col_encoding } else { qparams['encoding'] }
	scheme := store_url_scheme(base_url)
	// #184/#229 encryption-at-rest fail-closed: encrypt-key-id is honored on the
	// local subtree substrates — object-per-key (EncryptingObjectBackend seals
	// each object file, #114) and pack (EncryptingWrapper seals AEAD envelopes
	// into v2 keyed packs, #229). The s3 keyed slice landed (#229);
	// mem:// has no at-rest bytes at all and the document model has no object
	// graph to seal. Silently dropping the key and storing PLAINTEXT is the worst
	// failure for a security control (§9's fail-closed mandate), so an encryption
	// request on any substrate that cannot seal is a HARD error — never a silent
	// plaintext write. Schemes without a sealing path are rejected here; the
	// `file` arm rejects the document model after self-describing reopen resolves
	// the on-disk shape (so reopening an existing encrypted store via bare
	// `file://` still works), and s3 enforces its marker key at load.
	if auth['encrypt-key-id'] != '' && scheme !in ['file', 's3'] {
		// the URL a refusal prints never carries a userinfo password
		return store_encrypt_unsupported_err('scheme=${scheme}', store_url_redact_userinfo(base_url))
	}
	match scheme {
		'mem' {
			comp := if compression == '' { 'none' } else { compression }
			enc := if encoding == '' { 'cxbin' } else { encoding }
			ms := &MemStore{
				url:         url
				alias_res:   'store store-get-alias on ${url}'
				backend:     'mem'
				encoding:    enc
				compression: comp
				read_only:   read_only
				is_open:     true
				op_lock:     sync.new_mutex()
				model:       if doc_model { 'document' } else { '' }
			}
			id := store_register(ms)
			return store_handle_element(id, ms)
		}
		'file' {
			// #129 PR-G: `file` is the local-filesystem substrate across BOTH models.
			// Bare `file://` is SUBTREE (the universal default, spec §2/§3);
			// `document+file://` is the degenerate document model (the legacy flat
			// index). `?encoding=` names the subtree at-rest framing — `pack`
			// (default) or `object-per-key`. The retired `cxpack://` / `cxobj://`
			// tokens are exactly `file://?encoding=pack` / `…=object-per-key`.
			// Filesystem effect → `read` (read-path) / `write` (write-path).
			cap := if read_only { 'read' } else { 'write' }
			if d := cap_guard(cap, 'store open ${url}') {
				return d
			}
			if d := caps_path_guard(cap, store_path_from_url(base_url)) {
				return d
			}
			// #205.2: compression is a fail-closed normative requirement (store.md
			// §6.1/§10.2) — the at-rest compression path is not built, so a non-`none`
			// request is a hard error, NEVER accept-and-ignore (which would let a
			// caller believe data was compressed when it is stored raw). After the cap
			// gate so a denied open still reports CXER0271.
			if d := store_reject_unbuilt_compression(compression, url) {
				return d
			}
			root := store_path_from_url(base_url)
			if root == '' {
				return mk_err('cx-err:CXER1100',
					'E_STORE_UNRESOLVED_BACKEND: malformed file URL ${url}')
			}
			comp := if compression == '' { 'none' } else { compression }
			enc := if encoding == '' { 'cxbin' } else { encoding }
			// Self-describing reopen (spec §3): an existing store's on-disk marker
			// determines its model + framing; a stated value that contradicts it is a
			// hard error. A new/empty path uses the requested (URI) model + framing.
			mut want_doc := doc_model
			mut want_framing := framing
			det_model, det_framing := store_file_detect(root)
			if det_model != '' {
				if (model_prefix != '' || auth['model'] != '')
					&& want_doc != (det_model == 'document') {
					return store_open_integrity_err(
						'E_STORE_INTEGRITY_MISMATCH: stated model contradicts the on-disk store at ${root}')
				}
				if want_framing != '' && want_framing != 'cxbin' && det_framing != ''
					&& want_framing != det_framing {
					return store_open_integrity_err(
						'E_STORE_INTEGRITY_MISMATCH: stated encoding ${want_framing} contradicts on-disk ${det_framing} at ${root}')
				}
				want_doc = det_model == 'document'
				want_framing = det_framing
			}
			// #184/#229 fail-closed: both subtree framings (object-per-key #114,
			// pack #229) seal at rest; the DOCUMENT model (flat index — no object
			// graph) does not. Check the RESOLVED model (post self-describing
			// reopen) so a bare `file://` reopen of an existing encrypted store is
			// allowed, while a document file store with encrypt-key-id is a hard
			// error (never silent plaintext).
			if auth['encrypt-key-id'] != '' && want_doc {
				return store_encrypt_unsupported_err('the file document model', base_url)
			}
			if want_doc {
				if !read_only {
					// #292: sweep dead writers' orphaned snapshot temps before
					// touching the index (never the live index, never a live
					// pid's in-flight temp — see store_sweep_stale_tmp). Runs
					// BEFORE the shared-handle resolution: a same-root reopen
					// that lands on the live in-process MemStore (#628) is
					// still a writable open, and the sweep is filesystem
					// hygiene independent of handle sharing — after #628 the
					// old post-share call site was unreachable on exactly the
					// reopen path #292 exists for.
					store_sweep_stale_tmp(root)
				}
				// document model on `file` = the flat index store.
				if r := store_open_shared_or_conflict('file', root, read_only,
					'|document|${enc}|${comp}|')
				{
					return r
				}
				// #1005: no in-process share to join, so this is a FRESH writable
				// view of the root — the point where a second PROCESS has to be
				// refused. Before the load, so a conflicting open never even reads
				// a state the other writer is mutating.
				flk, flerr, flok := store_root_lock_take('file', root, read_only, url)
				if !flok {
					return flerr
				}
				mut ms := &MemStore{
					url:         url
					alias_res:   'store store-get-alias on ${url}'
					backend:     'file'
					root:        root
					encoding:    enc
					compression: comp
					read_only:   read_only
					is_open:     true
					model:       'document'
					op_lock:     sync.new_mutex()
					lock_key:    flk
				}
				idx := os.join_path(root, store_index_name)
				if os.exists(idx) {
					store_read_index(idx, mut ms) or {
						store_root_unlock(flk)
						return store_integrity_err(ms, err.msg())
					}
				} else if !read_only {
					os.mkdir_all(root) or {
						store_root_unlock(flk)
						return mk_err('cx-err:CXER1100',
							'E_STORE_UNRESOLVED_BACKEND: cannot create ${root}: ${err.msg()}')
					}
				}
				id := store_register(ms)
				return store_handle_element(id, ms)
			}
			// subtree model — object-per-key on request, pack by default.
			if want_framing == 'object-per-key' {
				if r := store_open_shared_or_conflict('cxobj', root, read_only,
					'${auth['encrypt-key-id']}||${enc}|${comp}|')
				{
					return r
				}
				// #1005 cross-process guard, as for the flat index arm.
				olk, olerr, olok := store_root_lock_take('cxobj', root, read_only, url)
				if !olok {
					return olerr
				}
				mut ms := &MemStore{
					url:         url
					alias_res:   'store store-get-alias on ${url}'
					backend:     'cxobj'
					root:        root
					encoding:    enc
					compression: comp
					read_only:   read_only
					is_open:     true
					op_lock:     sync.new_mutex()
					enc_key_id:  auth['encrypt-key-id']
					lock_key:    olk
				}
				if !read_only {
					os.mkdir_all(root) or {
						store_root_unlock(olk)
						return mk_err('cx-err:CXER1100',
							'E_STORE_UNRESOLVED_BACKEND: cannot create ${root}: ${err.msg()}')
					}
				}
				store_cxobj_load(mut ms) or {
					store_root_unlock(olk)
					return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
				}
				id := store_register(ms)
				return store_handle_element(id, ms)
			}
			// obj_pack attaches lazily in store_cxpack_load (store_cxpack_backend
			// picks keyed vs plain mode from enc_key_id, #229).
			if r := store_open_shared_or_conflict('cxpack', root, read_only,
				'${auth['encrypt-key-id']}||${enc}|${comp}|')
			{
				return r
			}
			// #779-class (stream 20 W2): a FRESH instance over this root must
			// not race an orphaned fold worker from a prior (closed) instance
			// — its segment renames/removals would interleave with this open's
			// discovery/load under a different lock identity. Shared opens
			// (above) never wait: their worker is legitimately theirs.
			// #1005 cross-process guard. THIS is the arm #993 measured dying:
			// two writing processes on one pack root collide on segment
			// numbering, the loser's segment file is clobbered, and the hole in
			// the sequence surfaces only at the NEXT open as CXER1120. Taken
			// before the quiesce and the load, so a refused open touches nothing.
			plk, plerr, plok := store_root_lock_take('cxpack', root, read_only,
				url)
			if !plok {
				return plerr
			}
			store_fold_quiesce_root(root)
			mut ms := &MemStore{
				url:         url
				alias_res:   'store store-get-alias on ${url}'
				backend:     'cxpack'
				root:        root
				encoding:    enc
				compression: comp
				read_only:   read_only
				is_open:     true
				op_lock:     sync.new_mutex()
				enc_key_id:  auth['encrypt-key-id']
				// #637: demand-paged object resolution is the DEFAULT — open
				// costs O(refs) and RSS tracks the working set. `[opts
				// eager="true"]` restores the whole-graph slurp + load-time
				// reconstruction for a caller that wants that check inline
				// (the same check the explicit `verify` op runs on demand).
				lazy_objects: auth['eager'] != 'true'
				lock_key:     plk
			}
			if !read_only {
				os.mkdir_all(root) or {
					store_root_unlock(plk)
					return mk_err('cx-err:CXER1100',
						'E_STORE_UNRESOLVED_BACKEND: cannot create ${root}: ${err.msg()}')
				}
			}
			store_cxpack_load(mut ms) or {
				store_root_unlock(plk)
				return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
			}
			id := store_register(ms)
			return store_handle_element(id, ms)
		}
		's3' {
			// §7.3: s3 is a SUBTREE object substrate (s3 × subtree × object-per-key),
			// NOT a document byte-source. Network I/O → `net` (deny-by-default first).
			// Unlike the document remotes below it does NOT set ms.remote: objects route
			// through the universal seam (obj_backend = S3ObjectBackend) and the live
			// object graph, so store_objgraph_active(s3) wins and the same doc yields the
			// same object hashes as every other substrate (cross-tier identity, §4.3).
			if d := cap_guard('net', 'store open ${url}') {
				return d
			}
			mut rb, errn, ok := store_remote_parse(base_url)
			if !ok {
				return errn
			}
			rb.tls_verify = tls_verify
			// #229: with encrypt-key-id, the durable backend is an EncryptingWrapper
			// over the S3 backend's KeyedObjectBackend seam (objects at rest = AEAD
			// envelopes keyed by plaintext hash; graph/dedup unchanged). KEK resolves
			// fail-closed here; store_s3_load enforces the at-rest marker.
			s3be := new_s3_object_backend(rb)
			mut s3ob := cxstore.ObjectBackend(s3be)
			if auth['encrypt-key-id'] != '' {
				kms := store_kek_kms(auth['encrypt-key-id'], '') or {
					return store_open_integrity_err( 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
				}
				s3ob = cxstore.ObjectBackend(cxstore.new_encrypting_wrapper(s3be,
					auth['encrypt-key-id'], kms))
			}
			mut ms := &MemStore{
				url:         url
				alias_res:   'store store-get-alias on ${url}'
				backend:     's3'
				encoding:    if encoding == '' { 'cxbin' } else { encoding }
				compression: if compression == '' { 'none' } else { compression }
				read_only:   read_only
				is_open:     true
				op_lock:     sync.new_mutex()
				model:       if doc_model { 'document' } else { '' }
				enc_key_id:  auth['encrypt-key-id']
				obj_backend: s3ob
			}
			store_s3_load(mut ms) or { return store_load_open_err(err.msg()) }
			// cx-platform-store#119: a failed lineage read fails the writable
			// open here, before anything is written to the bucket's lineage.
			if !read_only {
				store_s3_feed_open(mut ms) or { return store_load_open_err(err.msg()) }
			}
			id := store_register(ms)
			return store_handle_element(id, ms)
		}
		'cx-store', 'cx-store+xsp', 'cx-store+http', 'cx-store+https', 'cx-store+grpc',
		'cx-store+grpcs' {
			// NOTE: the retired cx-store+http(s) tokens stay in this NET-GATE list
			// deliberately — the capability refusal (CXER0271) must come FIRST;
			// granted callers then hit the retirement refusal in store_remote_parse.

			// §9: the store service wires perform network I/O → require `net`. Deny-by-default: the `net` capability gate is
			// the FIRST thing (security.md §2), BEFORE any backend-status check —
			// an ungranted caller gets CXER0271 and learns nothing about the
			// backend. Ops route over the transport per
			// key (#91); the docs map stays empty (never load the whole store).
			if d := cap_guard('net', 'store open ${url}') {
				return d
			}
			// #205.4: parse the QUERY-STRIPPED, model-prefix-stripped base_url — the
			// original `url` glued its `?…` query (and any `document+`) into the remote
			// object path (`…/objects/?cache=…/<hash>`). base_url keeps host/path/
			// userinfo (the cx-store:// token + store-name) intact.
			mut rb, errn, ok := store_remote_parse(base_url)
			if !ok {
				return errn
			}
			rb.tls_verify = tls_verify
			// cx-store:// store-wire bearer token (from open-opts; overrides any token
			// carried in the URL userinfo). Ignored by other schemes.
			if auth['bearer'] != '' {
				rb.bearer = auth['bearer']
			}
			mut ms := &MemStore{
				url:         url
				alias_res:   'store store-get-alias on ${url}'
				backend:     scheme
				encoding:    if encoding == '' { 'cxbin' } else { encoding }
				compression: if compression == '' { 'none' } else { compression }
				read_only:   read_only
				is_open:     true
				op_lock:     sync.new_mutex()
				remote:      rb
			}
			// #129 PR-B: a cx-store:// store-wire CLIENT also drives the OBJECT wire — put-doc
			// decomposes locally and transfers only the objects the daemon is missing,
			// get-doc resolves the ref over the wire and rebuilds from those objects. So
			// the client and the daemon share ONE object space ("change the URL, same
			// model"). `remote` stays set: the daemon serves the authoritative catalog
			// (list/iter/query/modify/delete); only put/get use the object wire (via
			// store_objwire_client). gRPC object-wire parity is a follow-up (item 4) — the
			// production transport here is the store wire over remote_http for the http schemes,
			// and the unary gRPC transport for the grpc schemes (item 4) — both drive
			// the SAME object verbs at parity, so the client decomposes + transfers only
			// missing objects regardless of wire.
			// Client identity (both service wires): open-opts xsp-did names the
			// client DID, xsp-seed-env names the env var holding its 32-byte
			// Ed25519 seed hex (the seed NEVER rides a URL or an opts literal).
			// Absent = anonymous (the daemon's floor policy decides). Validated
			// once here — a did/seed mismatch fails the open loudly, never a
			// confusing signature refusal at first op. The profile wire threads
			// it into the attach; the gRPC edge signs each call with it (G1a).
			if auth['xsp-did'] != '' || auth['xsp-seed-env'] != '' {
				did := auth['xsp-did']
				seed_env := auth['xsp-seed-env']
				if did == '' || seed_env == '' {
					return mk_err('cx-err:CXER1100',
						'E_STORE_UNRESOLVED_BACKEND: client identity needs BOTH xsp-did and xsp-seed-env open-opts (got one)')
				}
				seed_hex := os.getenv(seed_env)
				if seed_hex == '' {
					return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: xsp-seed-env "${seed_env}" is unset')
				}
				seed := hex.decode(seed_hex) or {
					return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: xsp-seed-env "${seed_env}" is not hex: ${err.msg()}')
				}
				if seed.len != 32 {
					return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: xsp-seed-env "${seed_env}" must hold a 32-byte Ed25519 seed (got ${seed.len} bytes)')
				}
				declared := did_key_bytes(did) or {
					return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: xsp-did "${did}" is not offline-resolvable (did:key/did:peer:0 in v1)')
				}
				priv := ed25519.new_key_from_seed(seed)
				derived := []u8(priv.public_key())
				if !crypto_ct_equal(declared, derived) {
					return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: xsp-seed-env "${seed_env}" does not derive xsp-did "${did}"')
				}
				rb.did = did
				rb.seed = seed
			}
			if scheme in ['cx-store', 'cx-store+xsp'] {
				// I5 stream 4 W6: THE store wire — the XSP store profile.
				if rb.did != '' {
					mut xs := unsafe { rb.xsp }
					xs.did = rb.did
					xs.seed = rb.seed
				}
				ms.obj_backend = cxstore.ObjectBackend(new_xsp_remote_object_backend(rb))
				// store.md §6.4 (cx-platform-store#63, #64): the session attaches at the open,
				// so the first operation is not a dial and a handshake; a daemon not there yet
				// leaves it to the first operation, which answers CXER1101 as before
				xcl_keepalive(rb)
			} else if scheme in ['cx-store+grpc', 'cx-store+grpcs'] {
				ms.obj_backend = cxstore.ObjectBackend(new_grpc_remote_object_backend(rb))
			}
			id := store_register(ms)
			return store_handle_element(id, ms)
		}
		else {
			return mk_err('cx-err:CXER1100',
				'E_STORE_UNRESOLVED_BACKEND: unknown URL scheme in ${url}')
		}
	}
}

// store_substrate_name maps an internal backend tag to its user-facing SUBSTRATE
// name (spec §2) for the `[store …]` handle + capabilities. The local subtree
// encodings (internally 'cxpack'/'cxobj' = pack / object-per-key framing) and the
// columnar document encoding are all the `file` (or `s3`) substrate — the retired
// `cxpack://`/`cxobj://` scheme tokens never leak to the surface.
fn store_substrate_name(ms &MemStore) string {
	return match ms.backend {
		'cxpack', 'cxobj' {
			'file'
		}
		'columnar' {
			if ms.columnar_s3 != none {
				's3'
			} else {
				'file'
			}
		}
		else {
			ms.backend
		}
	}
}

// store_guarantee_advert is the guarantee set THIS store surface advertises
// (stream 7 L123 — store.md §5/§6): `:linearizable-ref` (the CAS ref
// vocabulary — branch's fast-forward guard + the wire's expect= forms;
// declaring it flips expect-less ref writes to errors, F5),
// `:monotonic-reads` (content reads are immutable by construction; a
// read-only private view is frozen, a live handle's ref reads never
// rewind), and `:read-your-writes` — over a local backing or a
// service-tier remote (reads route to the daemon per op) but NEVER a
// byte-source remote (a caching fetch layer cannot prove its own writes
// visible back).
fn store_guarantee_advert(ms &MemStore) []string {
	if ms.replica_role {
		// Stream 9 (M8, distributed_store §6): the replica declaration
		// profile — CAN :prefix-consistent (chain-checkable),
		// :at-seq-pinned (up to the synced head), :monotonic-reads; MUST
		// refuse :read-your-writes and :linearizable-ref (offline ref
		// advance is exactly where the conflict values land). The refusal
		// is cst_check_floor's wiring-time shape, at open.
		return ['prefix-consistent', 'at-seq-pinned', 'monotonic-reads']
	}
	mut adv := ['linearizable-ref', 'monotonic-reads']
	if store_remote_active(ms) {
		if service_scheme(ms.remote.scheme) {
			adv << 'read-your-writes'
		}
	} else {
		adv << 'read-your-writes'
	}
	return adv
}

// store_floor_declared reports whether the handle's declared consistency
// floor carries a token (stream 7).
fn store_floor_declared(ms &MemStore, token string) bool {
	return token in ms.declared_consistency
}

pub fn store_handle_element(id int, ms &MemStore) cx.Node {
	writable := !ms.read_only
	mut e := cx.Element{
		name:  'store'
		attrs: [
			cx.Attribute{
				name:  'handle'
				value: cx.sv_of(i64(id))
			},
			cx.Attribute{
				name:  'backend'
				value: cx.sv_of(store_substrate_name(ms))
			},
			cx.Attribute{
				name:  'url'
				value: cx.sv_of(ms.url)
			},
			cx.Attribute{
				name:  'read'
				value: cx.sv_of(true)
			},
			cx.Attribute{
				name:  'write'
				value: cx.sv_of(writable)
			},
			cx.Attribute{
				name:  'list'
				value: cx.sv_of(true)
			},
			cx.Attribute{
				name:  'compression'
				value: cx.sv_of(ms.compression)
			},
			cx.Attribute{
				name:  'encoding'
				value: cx.sv_of(ms.encoding)
			},
		]
	}
	// Stream 7 (L123): the declared floor is inspectable on the handle —
	// inspection answers VALUES; only declarations refuse. Undeclared
	// handles carry no attribute (byte-identical to the pre-vocabulary
	// handle element).
	if ms.declared_consistency.len > 0 {
		mut toks := []string{}
		for t in ms.declared_consistency {
			toks << ':${t}'
		}
		e.attrs << cx.Attribute{
			name:  'consistency'
			value: cx.sv_of(toks.join(' '))
		}
	}
	return cx.mk_element(e)
}

// ── primitive dispatch ───────────────────────────────────────────────

// store_stdlib_builtin guards every handle-bearing op against concurrent
// access to one shared Store handle (#74 Defect 2). A non-blocking try_lock on
// the store's op_lock serializes ops; a contending thread (e.g. a `[par]`
// worker on the same handle) gets a clean E_STORE_HANDLE_RACE value instead of
// racing the docs/aliases maps and crashing. open/open-opts create a handle
// and take no per-store lock; ops whose handle doesn't resolve fall through so
// the inner op emits the precise invalid/closed-handle CXER.
// store_op_host_cap returns the host capability an op needs given the store's
// substrate, or '' when none is required (#206.2). Read ops need the read-side
// cap, write ops the write-side; a remote/networked substrate needs `net` for
// every op; the mem:// tier is capability-free (spec §15). This is the basis for
// the PER-OP re-check on the eval path: opening under a grant then narrowing with
// `[?with-caps [deny …]]` must actually deny subsequent ops on the open handle,
// and a forged `[store handle=N]` to a file/remote store must still hold the cap.
fn store_op_host_cap(name string, ms &MemStore) string {
	// networked substrates: any op is a net effect.
	if ms.remote != unsafe { nil } || ms.backend == 's3' {
		return 'net'
	}
	if ms.obj_backend != none {
		if _ := store_objwire_client(ms) {
			return 'net' // cx-store:// object wire
		}
	}
	if ms.backend == 'mem' {
		return '' // capability-free (spec §15)
	}
	// local substrates (file/cxpack/cxobj/columnar-file): read vs write.
	return if store_op_is_write(name) { 'write' } else { 'read' }
}

// store_op_is_write classifies a store builtin as a write-side (mutating) op.
// Non-write ops are reads; open/close/capabilities take no host cap and never
// reach the re-check.
fn store_op_is_write(name string) bool {
	return name in ['store-put-doc', 'store-put-docs', 'store-put-doc-text', 'store-put-doc-stream',
		'store-put-blob', 'store-delete-doc', 'store-modify-doc', 'store-set-alias',
		'store-delete-alias',
		'store-migrate', 'store-clone', 'store-push', 'store-pull', 'store-fetch', 'store-gc',
		'store-prune', 'store-rotate-kek', 'store-branch', 'store-branch-force']
}

// store_op_needs_no_cap names the introspection/lifecycle ops that take no host
// capability (open/open-opts are handled before dispatch; store-http-handle has its own
// net gate).
fn store_op_needs_no_cap(name string) bool {
	return name in ['store-close', 'store-capabilities']
}

pub fn store_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	return store_stdlib_builtin_with(name, args, none)
}

// store_stdlib_builtin_with is store_stdlib_builtin with a put-doc's PutPrep
// the caller already computed outside the op-lock (#784 S0: a journal append
// renders, parses and hashes its payload and entry docs under its per-stream
// lock only, so appends to disjoint streams do that work in parallel and hold
// the store's op-lock for the mutation and the flush).
fn store_stdlib_builtin_with(name string, args []cx.Node, given ?PutPrep) ?cx.Node {
	// every store builtin is named store-…; the hook is consulted for EVERY
	// stdlib builtin call, and store_builtin_run's entry heap-copies its PutPrep
	// (320 B) before its match falls through — paid by every [$json:parse],
	// [$msg:body-text], … in any program (cx-private#1910)
	if !name.starts_with('store-') {
		return none
	}
	if name == 'store-open' || name == 'store-open-opts' || args.len == 0 {
		return store_stdlib_builtin_inner(name, args)
	}
	mut ms := store_for_guard(args[0]) or { return store_stdlib_builtin_inner(name, args) }
	if ms.placed {
		// distributed_store.md §5.5: a store over groups
		return store_placed_builtin(mut ms, name, args)
	}
	// #206.2 per-op capability re-check (eval path only — the daemon runs
	// store_stdlib_builtin_inner under process-granted caps). Re-checking here
	// makes `[?with-caps [deny read/write/net]]` deny ops on an already-open
	// handle, and forces a forged `[store handle=N]` to a file/remote store to
	// hold the cap. mem:// is capability-free (spec §15), so a mem handle is
	// unaffected — which is correct, not a bypass.
	if !store_op_needs_no_cap(name) {
		reqcap := store_op_host_cap(name, ms)
		if reqcap != '' {
			if d := cap_guard(reqcap, 'store ${name} on ${ms.url}') {
				return d
			}
		}
	}
	// cx-platform-store#26: a local columnar table's first put-docs call
	// starts its bulk session: the collector at the bulk term until its close
	if name == 'store-put-docs' && ms.bulk_gc_term == 0 && store_columnar_is_local(ms) {
		store_bulk_gc_hold(mut ms)
	}
	mut prep := PutPrep{}
	mut preps := []PutPrep{}
	if g := given {
		prep = g
	} else if name == 'store-put-docs' {
		// cx-platform-store#26: every document's render, hash and parse
		// before the op-lock, as put-doc's (#17)
		preps = store_put_docs_preps(ms, args)
	} else if name == 'store-put-doc' && args.len == 2 {
		// https://github.com/cx-home/cx-platform-store/issues/174: a local object-graph put
		// that reads no text is addressed with no canonical text made (store_put_prep_hash)
		prep = store_put_prep_hash(ms, args[1]) or { store_put_prep(ms, name, args) }
	} else {
		prep = store_put_prep(ms, name, args)
	}
	if ms.op_lock == unsafe { nil } {
		if name == 'store-put-docs' {
			return store_put_docs_run_g(args, preps, []DocGraph{}) // its graphs a chunk at a time (#60)
		}
		return store_builtin_run(name, args, prep)
	}
	// #628: a SHARED store (same-root writable opens) has two legitimate
	// owners — contention BLOCKS (per-op serialization). A single-handle
	// store keeps the #74 single-owner contract: contention is a caller bug
	// ([par] over one handle) and refuses cleanly. Both paths go through the
	// reentrant owner-tid bookkeeping so the mutation/read funnels and the
	// group-commit flush scope nest on the same mutex instead of
	// self-deadlocking.
	if ms.open_count > 1 {
		if store_group_commit_eligible(ms, name) {
			return store_put_group_commit(mut ms, name, args, prep)
		}
		store_lock_enter(mut ms)
	} else {
		if !store_try_enter(mut ms) {
			// #617: contention from the store's OWN background fold worker is
			// not a caller bug — it holds the lock only for µs-scale plan/
			// commit bookkeeping (the pack I/O runs unlocked), so wait it out.
			// Only a genuine second user thread on a single-owner handle
			// refuses. fold_running is read WITHOUT the lock (an atomic load;
			// the worker clears it only after unlocking — #1411), so a `true`
			// here means "the worker may hold it": the fallback is blocking,
			// which is always safe (it is what shared stores do) — at worst a
			// real [par] misuse waits instead of refusing while a fold is live.
			// DUR-1: so is the background flusher's (it holds the lock only to
			// take its descriptors; the device flush runs unlocked)
			if stdatomic.load_u64(&ms.fold_running) != 0 || ms.bg_flush != unsafe { nil } {
				store_lock_enter(mut ms)
			} else {
				return mk_err(store_err_handle_race,
					'E_STORE_HANDLE_RACE: concurrent access to a shared Store handle — a Store is single-owner; shard (open separate handles per worker) for parallelism, `[par]` on one handle is unsupported')
			}
		}
	}
	if name == 'store-close' {
		// https://github.com/cx-home/cx-platform-store/issues/226 S3: the last close returns
		// only when no fold worker can still write in the store dir, a wait made after the
		// op-lock is let go (the worker needs it for its commit)
		r := store_builtin_run(name, args, prep)
		store_lock_exit(mut ms)
		store_close_fold_join(mut ms)
		return r
	}
	defer {
		store_lock_exit(mut ms)
	}
	if name == 'store-put-docs' {
		return store_put_docs_run_g(args, preps, []DocGraph{}) // its graphs a chunk at a time (#60)
	}
	return store_builtin_run(name, args, prep)
}

// ── cx-platform-store#17: group commit for writers sharing a store ──────────
//
// Writers on one shared store serialize on its op-lock, and each put-doc used
// to make its own flush under it: a segment-log append, a manifest append and
// two fsyncs per document, so N writers bought no throughput over one (and
// lost some to the lock handoff). A shared store's put-doc QUEUES its prepared
// put on the group commit (no op-lock) and waits for the batch that answers
// it. The first queued put that finds no flush running leads: it takes the
// op-lock ONCE, stages every queued put in queue order (store.md §10.1 "A
// group commit stages its batch under one op-lock hold"), flushes them once,
// and answers each — a refusal as soon as it is refused, a receipt after the
// flush. A put queued while that flush runs is handed the lead of the next
// batch when it ends, so the flush wakes only the writers it answered and
// that leader (before, every put took the op-lock to stage, and every flush
// woke every waiter: at W=64 and durability none the writers spent their
// time in those hand-offs, -49's profile). A put's receipt still means
// power-loss durable at its level: no put returns before a flush covering it
// lands; a failed flush fails every put it covered (the staged state stays
// authoritative and the next flush re-stages it, as before). A writer
// already inside a hold or holding the lock (a journal scope) and a
// single-owner handle keep the per-op path; a journal scope's ticket waits in
// store_gc_wait and is covered by whichever batch flushes next.

struct GcFail {
	lo  u64
	hi  u64
	msg string
}

// GcPut — one queued put-doc of the group commit: what the leader stages and
// what it answers. The leader writes the answer, then posts `sem`; the
// writer reads it after its wait (the semaphore orders the two).
@[heap]
struct GcPut {
	name string
	args []cx.Node
	prep PutPrep
mut:
	sem    &sync.Semaphore = unsafe { nil }
	lead   bool // handed the lead of the next batch
	done   bool // answered: res/has, or fail
	posted bool // answered before the flush (a refusal)
	has    bool
	res    cx.Node
	fail   string
}

@[heap]
struct GroupCommit {
mut:
	mu       &sync.Mutex = sync.new_mutex()
	cond     &sync.Cond  = unsafe { nil }
	durable  u64
	flushing bool
	fails    []GcFail
	flushes  u64
	done_at  i64      // the monotonic time the last flush finished (the trace's gap)
	queue    []&GcPut // put-docs waiting for the next batch (under mu)
	// the next leader's gather (store.md §10.1 "A leader gathers before it
	// stages"): the puts the last flush answered, the puts queued when it
	// ended, and its time from its leader's start to its device flush's end
	answered   int
	queued_end int
	cycle_ns   i64
	// the same for journal scopes' tickets (#784 W1): the highest ticket
	// that reached its wait, the scopes the last flush covered, and the
	// scopes staged past it when it ended
	seen       u64
	tix_answer int
	tix_end    int
	// the gather's naps: each time a gathering leader went to sleep before
	// its batch was whole (tests read it, cx-platform-store#17)
	gather_naps u64
	// the gather's wake (cx-platform-store#17): while a leader gathers,
	// gwant > 0 (the queue length it waits for) and the put that brings the
	// queue to it (or any ticket seen) posts gsem, so the leader stages as
	// soon as the last writer is back instead of on its next 50 us poll
	// (macOS rounds such a sleep up)
	gwant int
	gsem  &sync.Semaphore = unsafe { nil }
	// the gather's clock (cx-private#2037 W1, W=64): the monotonic time the
	// last put queued or the last scope staged while a leader gathered — the
	// gather's quarter runs from it, so it lasts while its writers keep coming
	// back (under mu)
	arrived_at i64
	// cx-private#2037 P6X counters (under mu; tests read them through
	// store_gc_stats): the device's busy time (each batch's sync, summed), the
	// span it is a share of (the first leader's start to the last sync's end),
	// the batches whose leader began (gathered, staged and wrote) while another
	// batch's sync was in flight, the ticket waiters answered after a wait, and the takes of mu
	// such a waiter made on its way out after its wake
	st_sync_ns    i64
	st_first_lead i64
	st_last_sync  i64
	st_overlapped u64
	st_acked      u64
	st_wake_takes u64
	// cx-private#2037 P24X (CX_2037_LEADIO, on unless =0 — the landing default —, read once at the
	// store's first group commit): the leader's log append is written after
	// it lets the store lock go, and published under the lock by the next
	// use of the log. st_lockw — the log / manifest appends written while a
	// leader held the store lock; st_lio — the batches whose append the
	// leader wrote after the lock
	leadio   bool
	st_lockw u64
	st_lio   u64
	st_wb    u64 // the batches that appended to the log (under the lock or after it)
	// cx-private#2037 P6X, read once at the store's first group commit:
	// `pipe` (CX_2037_PIPE, S-A) splits the commit into a write stage
	// (g.flushing: gather, stage, write the log) and a sync stage (g.syncing):
	// a written batch takes the sync stage behind the batch syncing now
	// (g.bwait + bsem: the one waiting batch is handed it) and hands the write
	// stage on, so the next batch is gathered and written while this one
	// syncs; `written` is the highest ticket a written batch covers. `wake`
	// (CX_2037_WAKE, S-C) parks each ticket waiter on its own semaphore
	// (`waiters`): its batch's leader answers it in place and it leaves
	// without taking mu, and the write stage is handed to the oldest waiter
	// that needs a new batch instead of a broadcast every waiter wakes to.
	pipe    bool
	wake    bool
	syncing bool
	bwait   bool
	bsem    &sync.Semaphore = unsafe { nil }
	written u64
	waiters []&GcWaiter
	// S-A's gather cut: while a batch syncs (since `sync_at`), the next
	// leader's gather ends in time for its stage and log write (lock wait
	// included; `last_write_ns`, a decaying max of the last ones) to end
	// when that sync does (`last_sync_ns`, a decaying min), so the device
	// syncs batch after batch
	sync_at       i64
	last_sync_ns  i64
	last_write_ns i64
}

// GcWaiter — a journal scope's ticket parked for its batch (CX_2037_WAKE):
// the leader writes `done` / `fmsg` (or `lead`), then posts `sem`; the
// waiter reads them after its wait (the semaphore orders the two)
@[heap]
struct GcWaiter {
	ticket u64
mut:
	sem  &sync.Semaphore = unsafe { nil }
	lead bool
	done bool
	fmsg string
}

// GcStats — store_gc_stats' copy of the group commit's P6X counters
pub struct GcStats {
pub:
	flushes    u64
	sync_ns    i64
	span_ns    i64
	overlapped u64
	acked      u64
	wake_takes u64
	lockw      u64
	lio        u64
	wb         u64
}

// store_gc_stats — the group commit's P6X counters (tests, cx-private#2037)
fn store_gc_stats(ms &MemStore) GcStats {
	if ms.gc_state == unsafe { nil } {
		return GcStats{}
	}
	mut g := ms.gc_state
	g.mu.@lock()
	st := GcStats{
		flushes:    g.flushes
		sync_ns:    g.st_sync_ns
		span_ns:    if g.st_first_lead > 0 { g.st_last_sync - g.st_first_lead } else { 0 }
		overlapped: g.st_overlapped
		acked:      g.st_acked
		wake_takes: g.st_wake_takes
		lockw:      g.st_lockw
		lio:        g.st_lio
		wb:         g.st_wb
	}
	g.mu.unlock()
	return st
}

// store_gc_stats_reset — zero the P6X counters (a test's warm-up is over)
fn store_gc_stats_reset(ms &MemStore) {
	if ms.gc_state == unsafe { nil } {
		return
	}
	mut g := ms.gc_state
	g.mu.@lock()
	g.st_sync_ns = 0
	g.st_first_lead = 0
	g.st_last_sync = 0
	g.st_overlapped = 0
	g.st_acked = 0
	g.st_wake_takes = 0
	g.st_lockw = 0
	g.st_lio = 0
	g.st_wb = 0
	g.mu.unlock()
}

// g_gc_gather_test_ns — a test's fixed gather bound (0: the rule's own)
__global g_gc_gather_test_ns = i64(0)

// g_gc_gather_test_total_ns — with g_gc_gather_test_ns, a test's fixed bound
// on the whole gather (0: g_gc_gather_test_ns bounds the whole gather too, as
// before the quarter ran from the last writer back)
__global g_gc_gather_test_total_ns = i64(0)

// g_gc_gather_poll — the gather polls every 50 us as before the wake
// (CX_STORE_GATHER_POLL=1 at the first group commit; A/B rows)
__global g_gc_gather_poll = false

// g_grp_take_reads / g_grp_take_reads_held — grp_take_stream's reads of the
// leaseholder's journal, and how many of them ran while the destination
// store's group-commit scope (and so its op-lock) was held
// (cx-private#2029; store_group_take_stream_test.v)
__global g_grp_take_reads = u64(0)
__global g_grp_take_reads_held = u64(0)

const gc_gather_cap_ns = i64(2 * time.millisecond)

// gc_gather_total_cap_ns — the most a gather lasts, whatever its writers do,
// unless the store's open says otherwise (`gather-max-ms`, MemStore.gather_max_ns)
const gc_gather_total_cap_ns = i64(8 * time.millisecond)

// gc_gather_env_ns — a store's gather ceiling at its open (cx-private#2037
// READ 3 gather sweep, design-private2037n): CX_2037_GATHER_MS in
// milliseconds, 0 to 1000, fractions allowed (0.5); 0: the leaders never
// gather. Unset, or not such a number: gc_gather_total_cap_ns (today's
// 8 ms). The open's own `gather-max-ms` is applied after and wins.
fn gc_gather_env_ns() i64 {
	v := os.getenv('CX_2037_GATHER_MS').trim_space()
	if v == '' {
		return gc_gather_total_cap_ns
	}
	for c in v {
		if !(c.is_digit() || c == `.`) {
			return gc_gather_total_cap_ns
		}
	}
	f := v.f64()
	if f < 0 || f > 1000 {
		return gc_gather_total_cap_ns
	}
	return i64(f * 1_000_000.0)
}

fn store_group_commit_eligible(ms &MemStore, name string) bool {
	if name != 'store-put-doc' || ms.backend != 'cxpack' || ms.read_only {
		return false
	}
	if ms.lock_owner == cap_thread_id() && ms.lock_depth > 0 {
		return false
	}
	return true
}

fn store_put_group_commit(mut ms MemStore, name string, args []cx.Node, prep PutPrep) ?cx.Node {
	if ms.gc_state == unsafe { nil } {
		store_lock_enter(mut ms)
		store_gc_init(mut ms)
		store_lock_exit(mut ms)
	}
	mut g := ms.gc_state
	mut e := &GcPut{
		name: name
		args: args
		prep: prep
		sem:  sync.new_semaphore()
	}
	g.mu.@lock()
	g.queue << e
	if g.gwant > 0 {
		g.arrived_at = i64(time.sys_mono_now())
		if g.queue.len >= g.gwant {
			g.gsem.post()
		}
	}
	mut lead := !g.flushing
	if lead {
		g.flushing = true
	}
	g.mu.unlock()
	if !lead {
		e.sem.wait()
		lead = e.lead
	}
	if lead {
		// this batch holds e: the queue is taken whole, and e is in it
		store_gc_lead(mut ms, mut g, e)
	}
	if e.fail != '' {
		return store_persist_err(ms, e.fail)
	}
	if !e.has {
		return none
	}
	return e.res
}

fn store_gc_init(mut ms MemStore) {
	if ms.gc_state == unsafe { nil } {
		mut g := &GroupCommit{}
		g.cond = sync.new_cond(g.mu)
		g.gsem = sync.new_semaphore()
		g.bsem = sync.new_semaphore()
		// cx-private#2037 P6X switches. CX_2037_WAKE is on unless =0 (=0:
		// the broadcast wake, as before). CX_2037_PIPE is OFF unless =1
		// (RULING LEVERS-ALL: default = today's behaviour) — a pipelined
		// append waits two device syncs (its writers rejoin the batch after
		// the one written during its sync), so it wins only where a batch's
		// restage + write outlasts a sync; box-2 W2 on M1b read it 0.61x at 16
		// writers and 0.71-0.93x at 64 (pp2037-p6xa b1.log)
		g.pipe = os.getenv('CX_2037_PIPE') == '1'
		g.wake = os.getenv('CX_2037_WAKE') != '0'
		g.leadio = os.getenv('CX_2037_LEADIO') != '0'
		if os.getenv('CX_STORE_GATHER_POLL') != '' {
			g_gc_gather_poll = true
		}
		ms.gc_state = g
	}
}

// store_gc_wait — the group commit's durability wait for a ticket staged
// under the op-lock (a journal scope, #614/#784 S0; the xsp serve path):
// returns once a flush covers `ticket`. The first waiter to find no flush in
// flight leads one batch (store_gc_lead): every record staged so far and
// every queued put, in ONE backend flush; the others sleep and are woken by
// it. A failed flush answers its error to every ticket it covered. The
// caller holds NO op-lock.
fn store_gc_wait(mut ms MemStore, ticket u64) ! {
	mut g := ms.gc_state
	g.mu.@lock()
	if ticket > g.seen {
		g.seen = ticket
		if g.gwant > 0 {
			g.arrived_at = i64(time.sys_mono_now())
			g.gsem.post()
		}
	}
	mut waited := false
	for g.durable < ticket {
		// the write stage is free and (CX_2037_PIPE) no written batch
		// already covers the ticket: this waiter leads the next batch
		if !g.flushing && (!g.pipe || ticket > g.written) {
			g.flushing = true
			g.mu.unlock()
			store_gc_lead(mut ms, mut g, unsafe { nil })
			g.mu.@lock()
			continue
		}
		if g_wl_stat {
			stdatomic.add_u64(&g_p2b_ns[11], 1)
		}
		if g.wake {
			// S-C: parked on its own semaphore; answered in place by its
			// batch's leader (no mu after the wake), or handed the lead
			mut w := &GcWaiter{
				ticket: ticket
				sem:    sync.new_semaphore()
			}
			g.waiters << w
			g.mu.unlock()
			w.sem.wait()
			if w.done {
				if w.fmsg != '' {
					return error(w.fmsg)
				}
				return
			}
			// handed the write stage (g.flushing is set for it)
			store_gc_lead(mut ms, mut g, unsafe { nil })
			g.mu.@lock()
			continue
		}
		g.cond.wait()
		// the wake re-took mu (P6X counter)
		g.st_wake_takes++
		waited = true
	}
	if waited {
		g.st_acked++
	}
	mut fmsg := ''
	for f in g.fails {
		if ticket > f.lo && ticket <= f.hi {
			fmsg = f.msg
			break
		}
	}
	g.mu.unlock()
	if fmsg != '' {
		return error(fmsg)
	}
}

// store_gc_lead — one batch of the group commit, run by the thread that set
// g.flushing (holding no lock): take the queue, stage every queued put under
// ONE op-lock hold, flush everything staged (the puts and every ticket staged
// before), then answer the batch's puts and hand the lead to the first put
// queued meanwhile — or clear g.flushing when none is. `own` is the
// leader's own put (nil for a ticket waiter): answered in place, not posted.
fn store_gc_lead(mut ms MemStore, mut g GroupCommit, own &GcPut) {
	mut t2 := if g_wl_stat { time.sys_mono_now() } else { u64(0) }
	g.mu.@lock()
	store_gc_gather(mut g, ms.gather_max_ns)
	mut batch := g.queue.clone()
	g.queue.clear()
	// CX_2037_PIPE: a batch written before this one may still be syncing —
	// this batch covers the tickets past it
	lo := if g.pipe { g.written } else { g.durable }
	if g.syncing {
		// this batch gathers and writes while another one syncs (P6X counter)
		g.st_overlapped++
	}
	pipe := g.pipe
	wake := g.wake
	g.mu.unlock()
	t_lead := time.sys_mono_now()
	if g_wl_stat {
		stdatomic.add_u64(&g_p2b_ns[4], int(t_lead - t2))
	}
	stdatomic.add_u64(&g_store_wl_gc_takes, 1) // P7X: the batch's one take, not an append's
	store_lock_enter(mut ms)
	t_locked := time.sys_mono_now()
	gs := g_wl_stat
	if gs {
		stdatomic.add_u64(&g_p2b_ns[5], int(t_locked - t_lead))
	}
	mut tg := t_locked
	lw0 := store_gc_log_writes(ms)
	mut lio := &cxstore.LeadIo(unsafe { nil })
	// store.md §10.1: the batch stages under this one hold, in queue order
	mut nput := 0
	for mut e in batch {
		if ms.flush_hold > 0 {
			// a scope is open on the lock (cannot happen for a fresh
			// acquisition, but never defer inside someone's hold): the put
			// runs in it, as the per-op path does
			r := store_builtin_run(e.name, e.args, e.prep)
			if res := r {
				e.has = true
				e.res = res
			}
			e.done = true
			continue
		}
		ms.flush_hold++
		r := store_builtin_run(e.name, e.args, e.prep)
		ms.flush_hold--
		res := r or {
			e.done = true
			continue
		}

		e.has = true
		e.res = res
		if is_err_value(res) {
			// a refused put staged nothing: answered now, not after the flush
			e.done = true
			continue
		}
		if lvl := store_commit_level_opt(e.args, 2) {
			store_note_commit_level(mut ms, lvl)
		} else {
			store_note_commit_level(mut ms, ms.durability)
		}
		ms.gc_staged++
		nput++
	}
	if gs {
		tg = gs_step(0, tg)
	}
	for mut e in batch {
		if e.done && voidptr(e) != voidptr(own) {
			e.posted = true
			e.sem.post()
		}
	}
	if gs {
		tg = gs_step(1, tg)
	}
	target := ms.gc_staged
	if ms.flush_hold == 0 {
		// #784 S2a: every act staged by the batch's scopes lands in ONE
		// sidecar append, before the batch's state append (append-ordered)
		store_lineage_drain(mut ms)
	}
	t_drained := time.sys_mono_now()
	if gs {
		gs_add(2, t_drained - tg)
		tg = t_drained
	}
	mut ferr := ''
	mut sh := &cxstore.SyncFd(unsafe { nil })
	mut sdev := u64(0)
	mut lvl := ms.durability
	if ms.flush_hold == 0 && (ms.flush_dirty || ms.held_recs.len > 0) {
		// W1-DUR: the batch flushes once, at the strongest level any of
		// its commits asked for
		lvl = store_take_flush_level(mut ms)
		ms.lead_full = lvl == .full
		ms.level_pinned = true
		ms.pinned_level = lvl
		ms.flush_dirty = false
		ms.held_recs = []
		// #784 S0: the leader's log append is written under the op-lock and
		// fsynced after it is released — the next batch queues meanwhile
		// (every put of this batch still waits for the fsync below)
		deferred := store_gc_defers_sync(ms)
		if deferred {
			ms.obj_pack.set_defer_sync(true)
			if g.leadio {
				// P24X: the append's bytes are written after the lock
				ms.obj_pack.set_leadio(true)
			}
		}
		// #784 S2b: the leader's refs checkpoint runs off the op-lock
		ms.bg_ckpt = true
		ms.ckpt_defer = deferred
		if gs {
			tg = gs_step(3, tg)
			ms.gs_on = true
			ms.gs_in_ns = 0
		}
		store_append_flush_backend(mut ms) or { ferr = err.msg() }
		if gs {
			ms.gs_on = false
			n := time.sys_mono_now()
			gs_add(4, n - tg - ms.gs_in_ns)
			tg = n
		}
		ms.bg_ckpt = false
		ms.ckpt_defer = false
		ms.level_pinned = false
		if deferred {
			ms.obj_pack.set_defer_sync(false)
			if g.leadio {
				ms.obj_pack.set_leadio(false)
				lio = ms.obj_pack.leadio_pending()
			}
			// cx-private#2037 P32X: the log's descriptor shared, not a dup an append
			sh = ms.obj_pack.take_sync_ref()
			if sh != unsafe { nil } {
				sdev = ms.obj_pack.log_dev(sh.fd)
			}
		}
	}
	// #784 W1 (W=64): a checkpoint this batch made due is frozen here, under
	// the op-lock as before, while the batch's log fsync already runs on
	// another thread: the freeze's ~5 ms of encoding overlaps the device
	// flush instead of delaying it
	if gs {
		tg = gs_step(5, tg)
	}
	mut syncer := []thread bool{}
	if ms.ckpt_due {
		ms.ckpt_due = false
		if lio != unsafe { nil } {
			// P24X: the freeze names this batch's objects — its append is
			// written and published first (here, under the lock); the fsync
			// below then covers it
			ms.obj_pack.leadio_settle() or {
				if ferr == '' {
					ferr = 'cxpack ${ms.root}: log append failed: ${err.msg()}'
				}
			}
		}
		if sh != unsafe { nil } {
			syncer << spawn cxstore.active_log_fsync_ref(sh, lvl, sdev)
		}
		store_gc_ckpt_freeze(mut ms) or {
			if ferr == '' {
				ferr = 'cxpack ${ms.root}: checkpoint freeze failed: ${err.msg()}'
			}
		}
	}
	t_flushed := time.sys_mono_now()
	lockw := store_gc_log_writes(ms) - lw0
	if gs {
		gs_add(6, t_flushed - tg)
		take_us := (t_flushed - t_locked) / 1000
		stdatomic.add_u64(&g_gs_takes, 1)
		stdatomic.add_u64(&g_gs_take_us, int(take_us))
		if take_us > 1000 {
			stdatomic.add_u64(&g_gs_take_long_n, 1)
			stdatomic.add_u64(&g_gs_take_long_us, int(take_us))
		}
	}
	store_lock_exit(mut ms)
	t_unlocked := time.sys_mono_now()
	if lio != unsafe { nil } {
		// P24X: the batch's log bytes, written with the store lock let go
		// (unless a use of the log under the lock wrote them meanwhile); the
		// fsync below follows them
		if !cxstore.leadio_write(mut lio) && ferr == '' {
			ferr = 'cxpack ${ms.root}: log append failed: ${lio.err}'
		}
	}
	t_written := time.sys_mono_now()
	mut t_sync := t_written
	mut next := &GcPut(unsafe { nil })
	mut handed := &GcWaiter(unsafe { nil })
	if pipe {
		// S-A: this batch is written; it takes the sync stage — behind the
		// batch syncing now, which hands it over when its sync returns (the
		// device syncs batches one at a time, in order) — and then hands the
		// write stage on, so the next batch gathers and writes meanwhile
		g.mu.@lock()
		g.written = target
		if g.syncing {
			g.bwait = true
			g.mu.unlock()
			g.bsem.wait()
			g.mu.@lock()
		} else {
			g.syncing = true
		}
		t_sync = time.sys_mono_now()
		g.sync_at = i64(t_sync)
		// the write estimate is a decaying max (a write later than its
		// estimate leaves the device idle; one earlier only splits a batch)
		wns := i64(t_written - t_lead)
		g.last_write_ns -= g.last_write_ns / 8
		if wns > g.last_write_ns {
			g.last_write_ns = wns
		}
		next, handed = store_gc_hand_write(mut g, target)
		g.mu.unlock()
		if next != unsafe { nil } {
			next.sem.post()
		}
		if handed != unsafe { nil } {
			handed.sem.post()
		}
		next = unsafe { nil }
		handed = unsafe { nil }
	}
	if syncer.len > 0 {
		if !syncer[0].wait() && ferr == '' {
			ferr = 'cxpack ${ms.root}: log fsync failed'
		}
	} else if sh != unsafe { nil } && !cxstore.active_log_fsync_ref(sh, lvl, sdev) && ferr == '' {
		ferr = 'cxpack ${ms.root}: log fsync failed'
	}
	t_synced := time.sys_mono_now()
	if gs {
		stdatomic.add_u64(&g_p2b_ns[6], int(t_unlocked - t_flushed))
		stdatomic.add_u64(&g_p2b_ns[7], int(t_written - t_unlocked))
		stdatomic.add_u64(&g_p2b_ns[8], int(t_sync - t_written))
		stdatomic.add_u64(&g_p2b_ns[9], int(t_synced - t_sync))
		defer {
			p2b_add(10, t_synced)
		}
	}
	if fab_trace_on() {
		eprintln('[fab-trace side=store step=gc-cycle tickets=${target - lo} puts=${batch.len} gap-us=${if g.done_at > 0 {
			(t_lead - g.done_at) / 1000
		} else {
			0
		}} lock-us=${(t_locked - t_lead) / 1000} drain-us=${(t_drained - t_locked) / 1000} write-us=${(t_flushed - t_drained) / 1000} unlock-us=${(t_unlocked - t_flushed) / 1000} lio-us=${(t_written - t_unlocked) / 1000} bwait-us=${(t_sync - t_written) / 1000} sync-us=${(t_synced - t_sync) / 1000}]')
	}
	g.mu.@lock()
	g.done_at = t_synced
	if g.st_first_lead == 0 {
		g.st_first_lead = i64(t_lead)
	}
	g.st_last_sync = i64(t_synced)
	g.st_sync_ns += i64(t_synced - t_sync)
	if pipe {
		// the sync estimate is a decaying min, for the same reason
		sns := i64(t_synced - t_sync)
		g.last_sync_ns += g.last_sync_ns / 8
		if g.last_sync_ns == 0 || sns < g.last_sync_ns {
			g.last_sync_ns = sns
		}
	}
	if ferr != '' {
		g.fails << GcFail{
			lo:  lo
			hi:  target
			msg: ferr
		}
		if g.fails.len > 64 {
			g.fails.delete(0)
		}
	}
	g.durable = target
	g.flushes++
	g.st_lockw += lockw
	if lio != unsafe { nil } {
		g.st_lio++
	}
	if lockw > 0 || lio != unsafe { nil } {
		g.st_wb++
	}
	mut answered := 0
	for mut e in batch {
		if !e.done {
			e.done = true
			e.fail = ferr
		}
		if !e.posted {
			answered++
		}
	}
	g.answered = answered
	g.queued_end = g.queue.len
	g.tix_answer = int(target - lo) - nput
	g.tix_end = if g.seen > target { int(g.seen - target) } else { 0 }
	g.cycle_ns = i64(t_synced - t_lead)
	mut post_b := false
	if pipe {
		// the sync stage passes to the batch written meanwhile, if one waits
		// (this batch handed the write stage on before its sync)
		if g.bwait {
			g.bwait = false
			post_b = true
		} else {
			g.syncing = false
			g.sync_at = 0
		}
	} else if g.queue.len > 0 {
		// the lead passes to the first put queued while this batch flushed
		next = g.queue[0]
		next.lead = true
	} else if wake {
		next, handed = store_gc_hand_write(mut g, target)
	} else {
		g.flushing = false
	}
	mut acked := []&GcWaiter{}
	if wake {
		// S-C: the parked tickets this batch covers are answered in place
		mut keep := []&GcWaiter{cap: g.waiters.len}
		for mut w in g.waiters {
			if w.ticket <= target {
				w.done = true
				w.fmsg = if w.ticket > lo { ferr } else { store_gc_fail_of(g, w.ticket) }
				acked << w
			} else {
				keep << w
			}
		}
		g.waiters = keep
		g.st_acked += u64(acked.len)
	} else {
		// ticket waiters (journal scopes) read g.durable
		g.cond.broadcast()
	}
	g.mu.unlock()
	if post_b {
		g.bsem.post()
	}
	for mut e in batch {
		if !e.posted && voidptr(e) != voidptr(own) {
			e.sem.post()
		}
	}
	for w in acked {
		w.sem.post()
	}
	if next != unsafe { nil } {
		next.sem.post()
	}
	if handed != unsafe { nil } {
		handed.sem.post()
	}
}

// store_gc_hand_write — the write stage passes on (under mu): to the first put
// queued meanwhile, else (CX_2037_WAKE) to the oldest parked ticket no written
// batch covers, else it is free (and, with the broadcast wake, every ticket
// waiter looks again). The caller posts the one it returns, after mu.
fn store_gc_hand_write(mut g GroupCommit, written u64) (&GcPut, &GcWaiter) {
	if g.queue.len > 0 {
		mut n := g.queue[0]
		n.lead = true
		return n, unsafe { nil }
	}
	if g.wake {
		for i in 0 .. g.waiters.len {
			mut w := g.waiters[i]
			if w.ticket > written {
				w.lead = true
				g.waiters.delete(i)
				return unsafe { nil }, w
			}
		}
	}
	g.flushing = false
	if !g.wake {
		g.cond.broadcast()
	}
	return unsafe { nil }, unsafe { nil }
}

// store_gc_release_write — the write stage passes on as a leader's would when
// it ends (store_gc_hand_write, then its post): tests that hold g.flushing by
// hand to stand for a flush in flight release it with this, whichever wake
// (CX_2037_WAKE) the store runs
fn store_gc_release_write(mut g GroupCommit) {
	g.mu.@lock()
	next, handed := store_gc_hand_write(mut g, g.written)
	g.mu.unlock()
	if next != unsafe { nil } {
		next.sem.post()
	}
	if handed != unsafe { nil } {
		handed.sem.post()
	}
}

// store_gc_fail_of — the failed flush's message that covered `ticket`, or ''
// (under mu)
fn store_gc_fail_of(g &GroupCommit, ticket u64) string {
	for f in g.fails {
		if ticket > f.lo && ticket <= f.hi {
			return f.msg
		}
	}
	return ''
}

// store_gc_gather — the next leader's gather (store.md §10.1 "A leader
// gathers before it stages", cx-platform-store#17), called under g.mu before
// the leader takes the queue. When the last flush answered more than one put,
// the leader waits until those puts' writers have queued again beside the
// puts already queued when it ended. Without it, writers that commit in turns
// split into two half batches that alternate (-54's trace: 1 and 15 puts, 8
// and 8), each put waiting out the other half's device flush before its own.
// A gather runs once per flush: it consumes `answered`. A lone writer's flush
// answered one put, so it never waits.
// Journal scopes (#784 W1) count the same way: the scopes the last flush
// covered must have staged again (their tickets reached store_gc_wait,
// g.seen), beside the scopes staged past it when it ended.
// The gather ends without them once a quarter of that flush's time (at most
// gc_gather_cap_ns) has passed with no writer coming back — since the flush
// ended, or since the last put queued or scope staged, whichever is later
// (g.arrived_at) — and in any case once that flush's whole time (at most
// `max_ns`: the store's `gather-max-ms`, 8 ms unless its open says otherwise)
// has passed since it ended. cx-private#2037 W1 at 64
// writers: the quarter ran from the flush's end alone, 64 writers stage one
// after the other through their handle (~45-60 us each, ~3 ms in all), and
// the gather ended at 1.2 ms with 38 of the 64 nearly every cycle — the
// device idle for a fifth of each cycle and the batch still split (6,440
// appends/s; held until every writer is back: 7,750). Writers that do NOT
// come back (a writer that computes between commits) still cost a quarter.
fn store_gc_gather(mut g GroupCommit, max_ns i64) {
	n := g.answered
	g.answered = 0
	nt := g.tix_answer
	g.tix_answer = 0
	if n + nt < 2 || g.done_at == 0 {
		return
	}
	want := n + g.queued_end
	// #784 W1: a journal scope's ticket counts as a put that queued again
	// once its scope has staged (store_gc_wait notes it in g.seen)
	want_t := u64(nt + g.tix_end)
	mut bound := g.cycle_ns / 4
	mut total := g.cycle_ns
	if g_gc_gather_test_ns > 0 {
		bound = g_gc_gather_test_ns
		total = if g_gc_gather_test_total_ns > 0 { g_gc_gather_test_total_ns } else { bound }
	} else {
		if bound > gc_gather_cap_ns {
			bound = gc_gather_cap_ns
		}
		if total > max_ns {
			total = max_ns
		}
		if bound > total {
			bound = total
		}
	}
	if total <= 0 {
		// `gather-max-ms=0`: the store's leaders never gather
		return
	}
	if g.pipe && !g.syncing {
		// S-A (CX_2037_PIPE): the device is idle — this batch writes and
		// syncs now, and the writers it would wait for gather behind it while
		// it syncs (a gather with no sync in flight is the device's idle time:
		// once one batch held every writer, each cycle waited for all of them
		// to stage again, 64 x ~80 us at W=64)
		return
	}
	end := g.done_at + total
	poll := g.gsem == unsafe { nil } || g_gc_gather_poll
	g.arrived_at = g.done_at
	if !poll {
		for g.gsem.try_wait() {}
		g.gwant = if want > 0 { want } else { 1 }
	}
	for g.queue.len < want || (if g.seen > g.durable { g.seen - g.durable } else { u64(0) }) < want_t {
		now := i64(time.sys_mono_now())
		mut deadline := (if g.arrived_at > g.done_at { g.arrived_at } else { g.done_at }) + bound
		if deadline > end {
			deadline = end
		}
		if g.pipe && g.syncing && g.sync_at > 0 && g.last_sync_ns > 0 {
			// S-A (CX_2037_PIPE): a batch is syncing — gather only until this
			// batch's write would end with that sync
			cut := g.sync_at + g.last_sync_ns - g.last_write_ns
			if deadline > cut {
				deadline = cut
			}
		}
		if now >= deadline {
			break
		}
		g.gather_naps++
		g.mu.unlock()
		left := time.Duration(deadline - now)
		if poll {
			time.sleep(if left < 50 * time.microsecond { left } else { 50 * time.microsecond })
		} else {
			// woken by the put that makes the batch whole, or a ticket seen
			g.gsem.timed_wait(left)
		}
		g.mu.@lock()
	}
	g.gwant = 0
}

// store_gc_ckpt_freeze — the checkpoint the leader's batch made due (#784 W1,
// W=64), run while the batch's log fsync is under way on another thread. The
// caller holds the op-lock. A seal still in flight is waited out only past
// twice the checkpoint floor (store_seal_clear_for_checkpoint's rule), and
// with the op-lock RELEASED: the worker never takes the lock, and the writers
// stage the next batch meanwhile instead of queueing behind a sleep. Once the
// lock is back every condition is read again — a direct flush may have
// adopted the seal, started another, or checkpointed — and the freeze runs
// only if the checkpoint is still due, no checkpoint is in flight and no seal
// is.
fn store_gc_ckpt_freeze(mut ms MemStore) ! {
	store_seal_poll(mut ms)!
	if ms.seal_job != unsafe { nil } {
		floor := store_refs_floor(ms)
		if ms.refs_delta <= 2 * floor {
			// the next leader's flush notes it again
			return
		}
		job := ms.seal_job
		if g_wl_stat {
			stdatomic.add_u64(&g_gs_freeze_waits, 1)
		}
		store_lock_exit(mut ms)
		cxstore.sync_hurry_enter()
		for stdatomic.load_u64(&job.done) == 0 {
			time.sleep(200 * time.microsecond)
		}
		cxstore.sync_hurry_exit()
		store_lock_enter(mut ms)
		if !ms.is_open {
			// the last handle closed meanwhile (its close joined the seal)
			return
		}
		store_seal_poll(mut ms)!
		if ms.seal_job != unsafe { nil } {
			return
		}
	}
	if !store_cxpack_refs_due(ms) || ms.ckpt_job != unsafe { nil } {
		return
	}
	store_ckpt_begin(mut ms)!
}

// store_leadio_settle — the group-commit leader's deferred log append
// (P24X) written and published, for a use of the log's state outside a flush
// (a failed write leaves its objects staged for the next flush)
fn store_leadio_settle(mut ms MemStore) {
	if ms.obj_pack != unsafe { nil } {
		ms.obj_pack.leadio_settle() or {}
	}
}

// store_gc_log_writes — the active log and manifest appends the store wrote
// itself so far (P24X: the leader's take reads them before and after)
fn store_gc_log_writes(ms &MemStore) u64 {
	mut n := ms.manifest_log.writes
	if ms.obj_pack != unsafe { nil } {
		n += ms.obj_pack.log_writes()
	}
	return n
}

// store_gc_defers_sync — the group-commit leader may fsync the active log
// outside the op-lock: a local cxpack store writing through its active log
// (not on Windows, whose log appends fsync in place).
fn store_gc_defers_sync(ms &MemStore) bool {
	$if windows {
		return false
	}
	return ms.backend == 'cxpack' && ms.obj_pack != unsafe { nil } && ms.obj_pack.active_on()
}

// store_flush_release_gc closes the OUTERMOST group-commit scope of a cxpack
// store through the group commit instead of flushing under the op-lock
// (#784 S0, journal.md §2.1/§2.1.1: disjoint streams commit in parallel).
// The scope's records are already staged in memory under the lock; the lock
// is released, then the caller waits until one group flush covers its
// ticket — so N appenders on one root pay one fsync between them, not N in
// a row behind the lock. Any other shape (a nested scope, a lock held deeper
// by this thread, another backend) is store_flush_release unchanged.
fn store_flush_release_gc(mut ms MemStore) ! {
	// W1-DUR: the scope's commit level (a journal append's own, else the
	// store's default) is noted for whichever flush covers it
	store_note_commit_level(mut ms, if ms.next_set { ms.next_level } else { ms.durability })
	ms.next_set = false
	if ms.backend != 'cxpack' || ms.read_only || ms.flush_hold != 1 || ms.lock_depth != 1 {
		return store_flush_release(mut ms)
	}
	ms.flush_hold = 0
	if !ms.flush_dirty && ms.held_recs.len == 0
		&& !(ms.lineage_pend.len > 0 && store_lineage_rides_log(ms)) {
		store_lineage_drain(mut ms)
		store_lock_exit(mut ms)
		return
	}
	store_gc_init(mut ms)
	ms.gc_staged++
	ticket := ms.gc_staged
	// cx-private#2037 P21X (CX_2037_OLPROBE): the scope's own staged objects
	// are asked of the held packs by this thread, with the lock let go, before
	// a leader stages them (the leader takes an answer at an unchanged G)
	// The keys are read here, under the op-lock; the probe's read section is
	// entered after the release (store_lock_exit runs the index follows,
	// which must never find this thread inside a section a change of the
	// packs would wait for)
	olp_keys := store_olp_keys(mut ms)
	mut olp_b := ms.obj_pack
	store_lock_exit(mut ms)
	if olp_keys.len > 0 {
		mut olp := olp_b.olp_begin(olp_keys)
		olp.run()
	}
	store_gc_wait(mut ms, ticket)!
}

// store_olp_keys — under the op-lock: the keys the outermost scope added to
// the sink, for its off-lock probe (none unless CX_2037_OLPROBE=1 on a
// plaintext cxpack store whose sink order is in step)
fn store_olp_keys(mut ms MemStore) []string {
	if !cxstore.olprobe_on() || ms.obj_pack == unsafe { nil } || ms.enc_key_id != '' {
		return []string{}
	}
	from := if ms.olp_from > ms.obj_flushed { ms.olp_from } else { ms.obj_flushed }
	if from >= ms.obj_sink.len() || from < 0 {
		return []string{}
	}
	return ms.obj_sink.hex_keys(from)
}

// store_note_commit_level — a commit staged under the op-lock asks for level
// `d`: the batch's level is the strongest asked (W1-DUR).
fn store_note_commit_level(mut ms MemStore, d cxstore.Durability) {
	for k in 0 .. 3 {
		if ms.job_noted[k] {
			ms.job_level[k] = cxstore.durability_strongest(ms.job_level[k], d)
		} else {
			ms.job_level[k] = d
			ms.job_noted[k] = true
		}
	}
	if ms.batch_noted {
		ms.batch_level = cxstore.durability_strongest(ms.batch_level, d)
	} else {
		ms.batch_level = d
		ms.batch_noted = true
	}
}

// background job kinds whose flush level follows the commits (#151 P1)
const store_job_kind_ckpt = 0
const store_job_kind_seal = 1
const store_job_kind_fold = 2

// store_take_job_level — cx-platform-store#151 P1 (store.md §10.1): the level a
// background job of kind `k` flushes at — the strongest any commit asked since
// the last job of that kind, else the store's default (nothing noted: the
// job flushes as the store's default asks, as before).
fn store_take_job_level(mut ms MemStore, k int) cxstore.Durability {
	lvl := if ms.job_noted[k] { ms.job_level[k] } else { ms.durability }
	ms.job_noted[k] = false
	return lvl
}

// store_take_flush_level — the level the next flush makes: the strongest any
// commit noted since the last flush, else the store's default (W1-DUR).
fn store_take_flush_level(mut ms MemStore) cxstore.Durability {
	lvl := if ms.batch_noted { ms.batch_level } else { ms.durability }
	ms.batch_noted = false
	return lvl
}

// store_set_flush_level — the level the next flush's log and manifest
// appends make (under the op-lock).
fn store_set_flush_level(mut ms MemStore, d cxstore.Durability) {
	if ms.obj_pack != unsafe { nil } {
		ms.obj_pack.set_level(d)
	}
	// DUR-1: a manifest append (a seal, a checkpoint, a new log) flushes as at
	// `full` under `background` — one flush a job, so the bound holds across
	// a rotation
	ms.manifest_log.level = if d == .background { cxstore.Durability.full } else { d }
}

// store_commit_level_opt — the `durability` opt of a call's opts map at
// args[i]: none when absent (the store's default applies); a level name the
// store does not know is refused by store_commit_level_check before it stages.
fn store_commit_level_opt(args []cx.Node, i int) ?cxstore.Durability {
	if args.len <= i {
		return none
	}
	v := jrn_map_get(args[i], 'durability') or { return none }
	return cxstore.durability_parse(v)
}

// store_commit_level_check refuses a `durability` opt that names no level
// (CXER1100, the precedent of an unbuilt compression: never accepted and
// ignored — a misspelt level never silently weakens a commit).
fn store_commit_level_check(args []cx.Node, i int) ?cx.Node {
	if args.len <= i {
		return none
	}
	v := jrn_map_get(args[i], 'durability') or { return none }
	if _ := cxstore.durability_parse(v) {
		return none
	}
	return store_durability_refusal(v)
}

fn store_durability_refusal(v string) cx.Node {
	return mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: durability `${v}` is not a level — full (the default: power-loss durable), barrier, background or none (store.md §10.1, W1-DUR); refusing rather than committing at a level nobody asked for')
}

// flush_interval_apply sets the background flusher's interval from the
// open's `flush-interval-ms` option (DUR-1, store.md §10.1): a whole number
// of milliseconds, 1 to 10000; anything else refuses the open (CXER1100).
fn flush_interval_apply(handle cx.Node, v string) ?cx.Node {
	n := v.trim_space().int()
	if n < 1 || n > 10000 || n.str() != v.trim_space() {
		return mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: flush-interval-ms `${v}` is not 1 to 10000 milliseconds (store.md §10.1, the background level\'s bound)')
	}
	mut ms := store_for_guard(handle) or { return none }
	ms.flush_interval_ms = n
	return none
}

// cold_cache_apply sets the cold block cache's bound from the open's
// `cold-cache-mb` option (store.md §10.1, cx-private#2037 M1): a whole number
// of MiB, 0 to 4096 (0: the images opened after map their files, as before
// the cache); the cache is the process's, so the last open's bound holds,
// and a lower bound evicts down to it at once.
// Anything else refuses the open (CXER1100).
fn cold_cache_apply(v string) ?cx.Node {
	n := v.trim_space().int()
	if n < 0 || n > 4096 || n.str() != v.trim_space() {
		return mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: cold-cache-mb `${v}` is not 0 to 4096 MiB (store.md §10.1, the bound of the block cache cold lookups read through; the default is 32)')
	}
	cold_cache_set_mb(n)
	return none
}

// gather_max_apply sets the most a commit leader's gather lasts from the
// open's `gather-max-ms` option (store.md §10.1 "A leader gathers before it
// stages", RULING GATHER-2037 (b)): a whole number of milliseconds, 0 to 1000
// (0: a leader never waits for the writers the last flush answered);
// anything else refuses the open (CXER1100).
fn gather_max_apply(handle cx.Node, v string) ?cx.Node {
	n := v.trim_space().int()
	if n < 0 || n > 1000 || n.str() != v.trim_space() {
		return mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: gather-max-ms `${v}` is not 0 to 1000 milliseconds (store.md §10.1, the most a commit leader waits for the writers the last flush answered; the default is 8)')
	}
	mut ms := store_for_guard(handle) or { return none }
	ms.gather_max_ns = i64(n) * 1_000_000
	return none
}

// durability_apply sets the store's default commit level from the open's
// `durability` option (W1-DUR).
fn durability_apply(handle cx.Node, v string) ?cx.Node {
	d := cxstore.durability_parse(v) or { return store_durability_refusal(v) }
	mut ms := store_for_guard(handle) or { return none }
	ms.durability = d
	store_set_flush_level(mut ms, d)
	// DUR-1: the background level's flusher runs while the store is at it
	if d == .background {
		store_bg_flush_start(mut ms)
		store_zero_ahead_set(mut ms, true)
	} else {
		store_bg_flush_stop(mut ms)
		store_zero_ahead_set(mut ms, false)
	}
	return none
}


// store_group_commit_flushes — flushes the group commit has made (tests).
fn store_group_commit_flushes(ms &MemStore) u64 {
	if ms.gc_state == unsafe { nil } {
		return 0
	}
	mut g := ms.gc_state
	g.mu.@lock()
	n := g.flushes
	g.mu.unlock()
	return n
}

// store_node_hash — cx-core-data#74: the Tier-1 address of a built node
// through the node lane (cx_node_hash_doc), for a node in the class whose
// render_canonical image reads back as the same tree (store_render_exact);
// none for any other node, whose caller takes the text lane. Byte-identical to
// cx_text_hash(render_canonical(n)) wherever it answers
// (store_node_lane_test.v, over the store and journal corpora).
fn store_node_hash(n cx.Node) ?string {
	h, _ := store_node_hash_text(n) or { return none }
	return h
}

// store_node_hash_text — store_node_hash and the strict-canonical bytes the
// address is of, as cx_node_hash_doc wrote them (cx_text_canonical's bytes of
// the node's rendering, the one trailing LF included): a put keeps them as
// the document's text instead of rendering the node again
// (cx-platform-store#29).
fn store_node_hash_text(n cx.Node) ?(string, string) {
	if !store_render_exact(n) {
		return none
	}
	h, canon := cx.cx_node_hash_doc(n) or { return none }
	return h, canon
}

// store_node_textual — `n` with every element's sole plain-string scalar item
// as the text node its rendering reads back as (cx-platform-store#26: a
// program builds `[customer [?str …]]` with a string scalar child), when that
// puts the tree in the node lane's class; none otherwise
fn store_node_textual(n cx.Node) ?cx.Node {
	if !n.is_element() {
		return none
	}
	e := n.element()
	mut items := []cx.Node{cap: e.items.len}
	mut changed := false
	for it in e.items {
		if e.items.len == 1 && it.kind() == .scalar_node && it.scalar_kind() == .string_type {
			items << cx.mk_text(it.string_value())
			changed = true
		} else if it.is_element() {
			if t := store_node_textual(it) {
				items << t
				changed = true
			} else {
				items << it
			}
		} else {
			items << it
		}
	}
	if !changed {
		return none
	}
	return cx.mk_element(cx.Element{
		...*e
		items: items
	})
}

// store_render_exact — an element tree render_canonical writes as plain
// `[name a=v … child …]` and the data reader reads back as the same tree:
// plain names (a letter, then letters, digits, `-`, `_`: no prefix, no
// reserved marker), attributes that are untyped strings or inline-typed
// integers (no ref), and element children only. Conservative: anything else
// (text and scalar items, floats, maps, sequences, anchors, tables, quote
// values) answers false. A finite float typed inline is in the class
// (cx-platform-store#59, #60).
fn store_render_exact(n cx.Node) bool {
	return store_render_exact_in(n, false)
}

// store_render_exact_in — store_render_exact; with `scalar_text`, an
// element's sole plain-string scalar item is in the class where its text
// would be (store_text_exact): the strict-canonical emitter writes it as that
// text, so the node hashes byte for byte as its textual copy
// (store_node_textual) and the lane needs no copy (cx-platform-store#29;
// cx-core-data node_hash_doc_test.v, a sole string scalar item hashes as the
// text it renders as)
fn store_render_exact_in(n cx.Node, scalar_text bool) bool {
	if !n.is_element() {
		return false
	}
	e := n.element()
	if !store_plain_name(e.name) || !store_meta_plain(e) {
		return false
	}
	for a in e.attrs {
		if !store_plain_name(a.name) || a.is_ref {
			return false
		}
		// a string, or an integer typed inline as the data reader types `n=1`;
		// an untyped integer is written quoted by the strict-canonical emitter
		// while its rendering reads back typed (store_node_lane_test.v)
		if a.value.is_string() {
			// cx-platform-store#59, #60: a decimal the data reader typed inline
			// (`lat=1.000`) is in the class where cx-core-data's node lane
			// writes it unchanged; cx_node_hash_doc decides, and refuses any
			// spelling its passes would write
			if a.has_dtype && a.dtype == .decimal_type {
				continue
			}
			// cx-core-data#101: an atom typed inline as the data reader types
			// `op=:create` (a sync delta's) — cx_node_hash_doc decides, as for
			// a decimal; a core that refuses it leaves the text lane as before
			if a.has_dtype && a.dtype == .atom_type {
				continue
			}
			if a.has_dtype || a.data_type() != none {
				return false
			}
		} else if a.value.is_float() && a.has_dtype && a.dtype == .float_type {
			// cx-platform-store#59, #60: a finite float typed inline as the
			// data reader types `lat=1.000` — cx-core-data's node lane writes
			// it with no pass, and its rendering reads back as the same float
			// (store_node_lane_float_test.v); a NaN or an infinity is not
			// written that way
			f := a.value.float_value()
			if f != f || f - f != 0.0 {
				return false
			}
		} else if !(a.value.is_int() && a.has_dtype && a.dtype == .int_type) {
			return false
		}
	}
	for it in e.items {
		if it.kind() == .text_node {
			// cx-platform-store#26: a text child (the bulk-load row's
			// `[customer c1]`) is in the class where its rendering reads
			// back as the same text node (store_text_exact)
			if !store_text_exact(it.text_node().value, e.items.len) {
				return false
			}
			continue
		}
		if scalar_text && it.kind() == .scalar_node && it.scalar_kind() == .string_type {
			if !store_text_exact(it.string_value(), e.items.len) {
				return false
			}
			continue
		}
		// cx-platform-store#151 (P8): an integer or bool scalar item (`[n 1]`,
		// a field of every sync record) reads back as the same scalar, and
		// cx_node_hash_doc writes it unchanged (it refuses any spelling its
		// passes would write); refused here, every put of such a record
		// rendered, parsed and hashed its text (store_node_lane_int_151_test.v)
		if scalar_text && it.kind() == .scalar_node
			&& (it.scalar_kind() == .int_type || it.scalar_kind() == .bool_type) {
			continue
		}
		// cx-platform-connector#55 F1: an atom scalar item (the `:cx.orders` of a fabric publish's
		// `[do :cx.orders [order …]]`) reads back as the same atom, as an atom attribute does
		// (cx-core-data#101); cx_node_hash_doc decides, refusing any spelling its passes would
		// write. Refused here, a 4 MB publish rendered, parsed and hashed its text in its one put
		// prep (journal_publish_atom_item_55_test.v)
		if scalar_text && it.kind() == .scalar_node && it.scalar_kind() == .atom_type {
			continue
		}
		if !store_render_exact_in(it, scalar_text) {
			return false
		}
	}
	return true
}

// store_meta_plain — `e` carries no anchor, merge, id, body reference, data
// type or table. It reads the fields: the accessors (`e.anchor()` …) take the
// heap element by value, a copy on the heap per call, five a node and the
// largest allocation share of a fields-shaped put (cx-platform-store#29).
fn store_meta_plain(e &cx.Element) bool {
	if !isnil(e.table) {
		return false
	}
	if isnil(e.meta) {
		return true
	}
	m := e.meta
	if _ := m.anchor {
		return false
	}
	if _ := m.merge {
		return false
	}
	if _ := m.id {
		return false
	}
	if _ := m.body_ref {
		return false
	}
	if _ := m.data_type {
		return false
	}
	return true
}

// store_text_exact — a text child the strict-canonical emitter writes so the
// data reader reads it back as the same text node: the element's only item,
// not empty, no white space at either end
fn store_text_exact(t string, items int) bool {
	return items == 1 && store_text_untrimmed(t)
}

// store_text_untrimmed is `t.len > 0 && t.trim_space() == t` without the trim's
// copy (cx-platform-store#26: one copy per text field of every put-doc, 81 of
// put-prep's 995 samples in a 1,000,000-row put-docs run): neither end is one
// of trim_space's ` \n\t\v\f\r`.
fn store_text_untrimmed(t string) bool {
	return t.len > 0 && !store_trim_space_byte(t[0]) && !store_trim_space_byte(t[t.len - 1])
}

fn store_trim_space_byte(c u8) bool {
	return c == ` ` || (c >= 9 && c <= 13) // ` `, \t \n \v \f \r
}

fn store_plain_name(s string) bool {
	if s.len == 0 || !s[0].is_letter() {
		return false
	}
	for c in s {
		if !(c.is_letter() || c.is_digit() || c == `-` || c == `_`) {
			return false
		}
	}
	return true
}

// PutPrep — a put-doc's pure work, done BEFORE the store's op-lock
// (cx-platform-store#17): the canonical text, its hash and its parse depend
// only on the caller's node, so N writers on one store render, hash and parse
// in parallel and hold the lock only for the store's own mutation and flush.
// cx-platform-store#99: the document a prep read or built is held as its
// elements (`elems`), and as a whole Document (`full`) only when it carries
// more (a prolog or a doctype): an inline cx.Document is 272 bytes (its
// optional doctype), and the slot was 320 bytes a document of a put-docs
// call's prep list. doc() is the Document either way.
struct PutPrep {
	ok     bool
	parsed bool
	// no_text — the address was taken with no canonical text made (store_put_prep_hash):
	// `canonical` is empty, and the put builds no record text (its store reads none)
	no_text   bool
	canonical string
	hash      string
	elems     []cx.Node
	full      &cx.Document = unsafe { nil }
	// cx-private#2037 P27X (CX_2037_APPHOLD): what an append's speculation made
	// of the document before the store lock (ap_prep_pre); nil otherwise
	pre &PutPre = unsafe { nil }
	// https://github.com/cx-home/cx-platform-fabric/issues/36 L1: the node lane took the document
	// on the object graph, so `canonical` is cx_emit_node's text plus one LF ($cx:serialize's bytes)
	lane bool
}

// doc is the document the prep read or built (an empty one when none)
fn (p &PutPrep) doc() cx.Document {
	if !isnil(p.full) {
		return *p.full
	}
	return cx.Document{
		elements: p.elems
	}
}

// put_prep_held is `d` as PutPrep holds it: its elements, and the Document
// itself only when it has a prolog or a doctype
fn put_prep_held(d cx.Document) ([]cx.Node, &cx.Document) {
	mut whole := d.prolog.len > 0
	if _ := d.doctype {
		whole = true
	}
	if whole {
		return []cx.Node{}, &cx.Document{
			...d
		}
	}
	return d.elements, unsafe { nil }
}

// store_put_prep_hash is the prep of a put-doc whose store reads no text of it: a local
// cxpack object-graph store (not the `document` model) keeps the tree as objects and its
// record is the graph (store_append ignores the text record), so the node lane's address is
// taken by cx_node_hash — the same address cx_node_hash_doc answers — and the strict
// canonical text that call also writes is not made (6.0 MB of a 12,000-child [index] put,
// https://github.com/cx-home/cx-platform-store/issues/174). None — the full prep — for a
// document with a subject (the sealed whole-object path reads its text), for a store whose
// columns would take the text (store_tc_put_cols reads `canonical` only when the graph does
// not hold its own), for a tree outside the node lane, and for every other store.
fn store_put_prep_hash(ms &MemStore, d cx.Node) ?PutPrep {
	if ms.read_only || store_remote_active(ms) || ms.backend != 'cxpack' || !store_objgraph_active(ms)
		|| ms.model == 'document' || ms.col != unsafe { nil } || ms.flush_hold > 0 {
		return none
	}
	if store_tc_keeps(ms) && !store_tc_holds_text(ms) && store_tc_may_hold_cols(d) {
		return none
	}
	if _ := store_subject_attr(d) {
		return none
	}
	if _ := store_objwire_client(ms) {
		return none
	}
	if !store_render_exact_in(d, true) {
		return none
	}
	h := cx.cx_node_hash(d) or { return none }
	gnode := store_node_textual(d) or { d }
	return PutPrep{
		ok:      true
		no_text: true
		hash:    h
		elems:   [gnode]
		parsed:  true
	}
}

// g_store_prep_doc_n — store_put_prep_doc calls: a document prepped (counted by tests: a journal
// append preps its payload once, cx-platform-connector#55 journal_run_oversize_55_test.v)
__global g_store_prep_doc_n = u64(0)

// g_store_prep_text_n — the preps the node lane refused: rendered, and (object graph) parsed back
// and hashed as text (cx-platform-connector#55 journal_publish_atom_item_55_test.v)
__global g_store_prep_text_n = u64(0)

// g_store_node_lane_n — the put preps that walked their document through the node lane (or
// rendered it): a kept prep makes none (connector#55 P10, journal_run_kept_55_test.v)
__global g_store_node_lane_n = u64(0)

fn store_put_prep(ms &MemStore, name string, args []cx.Node) PutPrep {
	if name !in ['store-put-doc', 'store-put-doc-stream'] || args.len < 2 {
		return PutPrep{}
	}
	return store_put_prep_doc(ms, args[1], []cx.Node{}, unsafe { nil })
}

// store_put_prep_doc is store_put_prep of one document `d`, its node lane over
// `sc` when given (cx-platform-store#99: put-docs' prep range owns one
// cx.NodeHashScratch, so a document's address and text are carved out of the
// range's shared blocks — no builder, digest or address per document — and
// the range hands the document itself, with no argument list per document);
// nil takes cx_node_hash_doc, as a single put does. `one`, when given, is `d`
// as a one-element view of the caller's own list (the batch's items): the
// columnar lane's document is that view rather than a new list a document.
fn store_put_prep_doc(ms &MemStore, d cx.Node, one []cx.Node, sc &cx.NodeHashScratch) PutPrep {
	g_store_prep_doc_n++
	if ms.read_only || store_remote_active(ms) {
		return PutPrep{}
	}
	// connector#55 P10: a published event whose reader kept its received canonical text (a 4 MB
	// publish over the run lane's bound) is hashed as it came: no node lane, no render
	if g_jrn_kept_live > 0 {
		if kp := store_put_prep_kept(ms, d) {
			return kp
		}
	}
	g_store_node_lane_n++
	// cx-platform-store#29: the node lane's class is decided first, in one
	// pass (store_node_lane); a node in it keeps the strict-canonical bytes its
	// address was taken of as its text — the text put-doc-text keeps for the
	// same document — and is not rendered again; any other node renders
	// through render_canonical as before
	node, lane_hash, lane_text := store_node_lane_sc(d, sc)
	lane := lane_hash != ''
	if !lane {
		g_store_prep_text_n++
	}
	canonical := if lane { lane_text } else { render_canonical(d) }
	if store_objgraph_active(ms) && ms.model != 'document' {
		// cx-core-data#74: a node whose render reads back as itself hashes
		// through the node lane — no parse of its own rendering at all; the
		// object graph is built from the node (store_node_lane_test.v: the
		// address and the graph's root are the text lane's)
		if lane {
			// the object graph is built from the tree the text reads back as:
			// a sole string scalar item becomes the text node it renders as
			// (store_node_textual), so the graph's root is the text lane's
			gnode := store_node_textual(node) or { node }
			return PutPrep{
				ok:        true
				canonical: canonical
				hash:      lane_hash
				elems:     [gnode]
				parsed:    true
				lane:      true
			}
		}
		// cx-core-data#70: the address and the object graph's tree from ONE
		// parse of the canonical text (it was parsed twice — the hash's parse,
		// then cx.parse — ~2-4 % of a writer, cx-platform-store#17). The
		// address is cx_text_hash's, byte for byte; a text the one-parse
		// entry refuses takes the two-step path below, as before.
		if h1, d1 := cx.cx_text_hash_doc(canonical) {
			e1, f1 := put_prep_held(d1)
			return PutPrep{
				ok:        true
				canonical: canonical
				hash:      h1
				elems:     e1
				full:      f1
				parsed:    true
			}
		}
	}
	// cx-platform-store#29: the node lane's node rides to a columnar table's
	// part writer, which then reads no parse of the canonical text
	hash := if lane { lane_hash } else { cx.cx_text_hash(canonical) or { return PutPrep{} } }
	if store_objgraph_active(ms) && ms.model != 'document' {
		doc := cx.parse(canonical) or { return PutPrep{
			ok:        true
			canonical: canonical
			hash:      hash
		} }
		e2, f2 := put_prep_held(doc)
		return PutPrep{
			ok:        true
			canonical: canonical
			hash:      hash
			elems:     e2
			full:      f2
			parsed:    true
		}
	}
	if lane && ms.col != unsafe { nil } {
		// the lane hands back `d` itself, so the caller's one-element view is
		// its document (cx-platform-store#99)
		return PutPrep{
			ok:        true
			canonical: canonical
			hash:      hash
			elems:     if one.len == 1 { one } else { [node] }
			parsed:    true
		}
	}
	return PutPrep{
		ok:        true
		canonical: canonical
		hash:      hash
	}
}

// store_node_lane — the node lane's tree and address for `n`
// (store_node_hash), a sole plain-string scalar item counted as the text node
// it renders as; an empty address when `n` is outside the class. The tree is
// `n` itself: a columnar part reads a string scalar leaf as it reads a text
// leaf, and a put into an object graph takes the textual copy then
// (store_put_prep).
fn store_node_lane(n cx.Node) (cx.Node, string, string) {
	return store_node_lane_sc(n, unsafe { nil })
}

// store_node_lane_sc is store_node_lane with the address and text taken
// through `sc` when given (cx.NodeHashScratch: cx_node_hash_doc's answers,
// byte for byte, out of the scratch's reused memory; cx-platform-store#99)
fn store_node_lane_sc(n cx.Node, sc &cx.NodeHashScratch) (cx.Node, string, string) {
	// cx-platform-store#29: one exactness walk over `n` itself, its sole
	// string scalar items taken where their text would be; no textual copy
	// (an element, an items array and a text node per field, the largest
	// share of a fields row's allocations): `n` hashes as that copy does
	if !store_render_exact_in(n, true) {
		return n, '', ''
	}
	if isnil(sc) {
		h, canon := cx.cx_node_hash_doc(n) or { return n, '', '' }
		return n, h, canon
	}
	mut s := unsafe { sc }
	h, canon := s.hash_doc(n) or { return n, '', '' }
	return n, h, canon
}

fn store_stdlib_builtin_inner(name string, args []cx.Node) ?cx.Node {
	return store_builtin_run(name, args, PutPrep{})
}

fn store_builtin_run(name string, args []cx.Node, prep PutPrep) ?cx.Node {
	// cx-platform-store#115 S3: what an s3 open left unread is read before a
	// verb that may walk it (store_s3_lazy_names.v)
	if le := store_lazy_verb_gate(name, args) {
		return le
	}
	match name {
		'store-open' {
			url := store_arg_str(args[0]) or { return none }
			return store_open_impl(url, '', '', false, true, map[string]string{})
		}
		'store-open-opts' {
			url := store_arg_str(args[0]) or { return none }
			mut compression := ''
			mut encoding := ''
			mut read_only := false
			mut tls_verify := true
			mut auth := map[string]string{}
			if args.len > 1 {
				opts := args[1]
				if opts.is_map_node() || opts.is_element() {
					// A CX map literal ({"k": v}) materializes as a MAP VALUE
					// whose fields are MapEntry, not attrs. Reading only
					// .attrs silently dropped every such opt — for
					// encrypt-key-id that meant a PLAINTEXT store where the
					// caller asked for a sealed one (fail-open, violating
					// store.md §9 fail-closed). Collect both shapes.
					mut kvs := []cx.Attribute{}
					for e in opts.map_entries() {
						if e.is_decl() {
							continue
						}
						match e.value.kind() {
							.scalar_node {
								kvs << cx.Attribute{
									name:  e.key_str()
									value: e.value.scalar_value()
								}
							}
							.text_node {
								kvs << cx.Attribute{
									name:  e.key_str()
									value: cx.sv_of(e.value.text_node().value)
								}
							}
							else {}
						}
					}
					if opts.is_element() {
						for a in opts.element().attrs {
							kvs << a
						}
						for it in opts.element().items {
							if it.is_element() && it.element().items.len == 1 {
								inner := it.element().items[0]
								match inner.kind() {
									.scalar_node {
										kvs << cx.Attribute{
											name:  it.element().name
											value: inner.scalar_value()
										}
									}
									.text_node {
										kvs << cx.Attribute{
											name:  it.element().name
											value: cx.sv_of(inner.text_node().value)
										}
									}
									else {}
								}
							}
						}
					}
					for a in kvs {
						val := cx.scalar_value_str_public(a.value)
						match a.name {
							'compression' { compression = val }
							'encoding' { encoding = val }
							'read-only' { read_only = val == 'true' }
							'tls-verify' { tls_verify = val != 'false' }
							// cx-store:// store-wire bearer token (#78)
							'bearer' { auth['bearer'] = val }
							// cx-store(+xsp):// client identity (I5 stream 4 W6):
							// the DID + the env var naming its Ed25519 seed hex.
							'xsp-did' { auth['xsp-did'] = val }
							'xsp-seed-env' { auth['xsp-seed-env'] = val }
							// #129 B2: storage model — 'document' = degenerate
							// one-object-per-doc; default/'subtree' = decompose.
							'model' { auth['model'] = val }
							// #129 D5 (G3-Q3): declared columnar schema (a path to a
							// cx-stdlib/validate [schema …] file). Pins + validates.
							'schema' { auth['schema'] = val }
							// #114 (PR-E): encryption-at-rest tenant key-id on a local
							// object substrate (KEK from env CX_STORE_KEK_<id>).
							'encrypt-key-id' { auth['encrypt-key-id'] = val }
							// store.md §6.5 (#798): the declared range indexes,
							// whitespace-separated PATH/@attr specs.
							'range-index' { auth['range-index'] = val }
							// store.md §6.8 (#40): the declared spatial indexes,
							// whitespace-separated point PATHs.
							'spatial-index' { auth['spatial-index'] = val }
							// store.md §6.5a (cx-platform-store#43): the element-name index.
							'name-index' { auth['name-index'] = val }
							// store.md §6.5d (cx-platform-store#93): the decoded-document cache.
							'doc-cache' { auth['doc-cache'] = val }
							// store.md §6.6a (cx-platform-store#93): the column cache.
							'col-cache' { auth['col-cache'] = val }
							// store.md §6.6a (cx-platform-store#108): the visit at the open.
							'col-warm' { auth['col-warm'] = val }
							// cx-platform-store#93: the retired SQL column projection, refused by name.
							'sql-columns' { auth['sql-columns'] = val }
							// store.md §6.9 (cx-platform-store#39): the stored full-text index.
							'ft-index' { auth['ft-index'] = val }
							'triple-index' { auth['triple-index'] = val }
							// store.md §6.7 (#801): the visibility lattice + its base label.
							'visibility' { auth['visibility'] = val }
							'visibility-base' { auth['visibility-base'] = val }
							// store.md §10.1 (W1-DUR): the default commit durability.
							'durability' { auth['durability'] = val }
							// DUR-1: the background level's flush interval
							'flush-interval-ms' { auth['flush-interval-ms'] = val }
							// store.md §10.1: the most a commit leader's gather lasts
							'gather-max-ms' { auth['gather-max-ms'] = val }
							// store.md §10.1 (cx-private#2037 M1): the cold block cache's bound
							'cold-cache-mb' { auth['cold-cache-mb'] = val }
							// distributed_store.md §5.5 (#45): a document store over groups
							'placement' { auth['placement'] = val }
							'tenant' { auth['tenant'] = val }
							'group-voters' { auth['group-voters'] = val }
							else {}
						}
					}
				}
			}
			// the cold block cache's bound holds for the images THIS open opens
			// (0: they map, as before the cache), so it is set before them
			if cv := auth['cold-cache-mb'] {
				if cerr := cold_cache_apply(cv) {
					return cerr
				}
			}
			res := store_open_impl(url, compression, encoding, read_only, tls_verify,
				auth)
			if (auth['placement'] or { '' }) == 'true' && !is_err_value(res) {
				if perr := store_placed_attach(res, url, auth) {
					return perr
				}
			}
			if decl := auth['range-index'] {
				if !is_err_value(res) {
					if rerr := store_range_apply(res, decl) {
						return rerr
					}
				}
			}
			if sdecl := auth['spatial-index'] {
				if !is_err_value(res) {
					if serr := store_spatial_apply(res, sdecl) {
						return serr
					}
				}
			}
			if nv := auth['name-index'] {
				if !is_err_value(res) {
					if nerr := store_name_index_apply(res, nv) {
						return nerr
					}
				}
			}
			if dv := auth['doc-cache'] {
				if !is_err_value(res) {
					if derr := store_doc_cache_apply(res, dv) {
						return derr
					}
				}
			}
			if cv := auth['col-cache'] {
				if !is_err_value(res) {
					if cerr := store_col_cache_apply(res, cv) {
						return cerr
					}
				}
			}
			if wv := auth['col-warm'] {
				if !is_err_value(res) {
					if werr := store_col_warm_apply(res, wv) {
						return werr
					}
				}
			}
			if sv := auth['sql-columns'] {
				if !is_err_value(res) {
					return store_sql_columns_retired(sv)
				}
			}
			if fv := auth['ft-index'] {
				if !is_err_value(res) {
					if ferr := store_ft_index_apply(res, fv) {
						return ferr
					}
				}
			}
			if tv := auth['triple-index'] {
				if !is_err_value(res) {
					if terr := store_triple_index_apply(res, tv) {
						return terr
					}
				}
			}
			if fv := auth['flush-interval-ms'] {
				if !is_err_value(res) {
					if ferr := flush_interval_apply(res, fv) {
						return ferr
					}
				}
			}
			if dv := auth['durability'] {
				if !is_err_value(res) {
					if derr := durability_apply(res, dv) {
						return derr
					}
				}
			}
			if gv := auth['gather-max-ms'] {
				if !is_err_value(res) {
					if gerr := gather_max_apply(res, gv) {
						return gerr
					}
				}
			}
			if vdecl := auth['visibility'] {
				if !is_err_value(res) {
					if verr := vis_apply(res, vdecl, auth['visibility-base'] or { '' }) {
						return verr
					}
				}
			}
			// Stream 7 (L122/L123): the consistency floor — declared tokens
			// validate ONCE here against the surface's advertised guarantee
			// set; an unsatisfiable declaration refuses the open (CXER4990),
			// it never opens degraded.
			if args.len > 1 {
				// stream 9 (M8): opts.replica marks the handle a REPLICA
				// surface BEFORE the floor validates — the declaration
				// profile is the advert the floor checks against.
				mut is_replica := false
				opts1 := args[1]
				for e in opts1.map_entries() {
					if e.is_decl() || e.key_str() != 'replica' {
						continue
					}
					if e.value.is_scalar_node() {
						is_replica = cx.scalar_value_str_public(e.value.scalar_node().value) == 'true'
					} else if e.value.is_text_node() {
						is_replica = e.value.text_node().value == 'true'
					}
				}
				if opts1.is_element() {
					for oit in opts1.element().items {
						if oit.is_element() && oit.element().name == 'replica' && oit.element().items.len > 0 {
							ov := oit.element().items[0]
							if ov.is_scalar_node() {
								is_replica = cx.scalar_value_str_public(ov.scalar_node().value) == 'true'
							} else if ov.is_text_node() {
								is_replica = ov.text_node().value == 'true'
							}
						}
					}
				}
				if is_replica && !is_err_value(res) {
					if sid0 := store_handle_of(res) {
						if mut sms0 := store_lookup(sid0) {
							sms0.replica_role = true
						}
					}
				}
				cdecl, cerr, cok := cst_read_declared(args[1], 'store:open')
				if !cok {
					return cerr
				}
				if cdecl.len > 0 {
					if is_err_value(res) {
						return res
					}
					sid := store_handle_of(res) or { return res }
					mut sms := store_lookup(sid) or { return res }
					if e := cst_check_floor(cdecl, 'store:open', store_guarantee_advert(sms)) {
						store_stdlib_builtin_inner('store-close', [res]) or {
							store_null()
						}
						return e
					}
					sms.declared_consistency = cdecl
					return store_handle_element(sid, sms)
				}
			}
			return res
		}
		'store-put-doc', 'store-put-doc-stream' {
			// mem:// streaming has no distinct wire from the in-process
			// doc: the source's canonical bytes ARE the doc, so the
			// returned hash is identical to put-doc (§3.2).
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			if ms.read_only {
				return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
			}
			// P27X READ: the put's steps when it runs in an append's stepped hold
			mut apt := ap_put(ms, 0, 0)
			// RULED: CO-2 (#975): a store document write is an externalizing
			// effect — a document containing an [err] at any depth refuses
			// (CXER0275) unless the optional opts arg carries errs=:permit.
			// Blob writes stay exempt by construction (opaque bytes).
			if !(args.len > 2 && errs_permitted_node(args[2])) {
				if hit := find_err_at_rest(args[1]) {
					return err_boundary_refusal('store document write', hit)
				}
			}
			if ms.backend == 'columnar' && ms.columnar_schema != '' {
				if v := store_columnar_schema_violation(ms, cx.Document{
					elements: [
						args[1],
					]
				})
				{
					return v
				}
			}
			// store.md §6.7 (#801): fail-closed — an undeclared label refuses.
			if vrej := vis_put_check(ms, args[1]) {
				return vrej
			}
			// store.md §10.1 (W1-DUR): a `durability` opt names a level or
			// refuses; a named level is noted for the flush that covers it.
			if drej := store_commit_level_check(args, 2) {
				return drej
			}
			if lvl := store_commit_level_opt(args, 2) {
				store_note_commit_level(mut ms, lvl)
			}
			canonical := if prep.ok { prep.canonical } else { render_canonical(args[1]) }
			hash := if prep.ok {
				prep.hash
			} else {
				cx.cx_text_hash(canonical) or {
					return store_integrity_err(ms,
						'E_STORE_INTEGRITY_MISMATCH: hash failed: ${err.msg()}')
				}
			}
			// Stream 20 (#692): reserved subject vocabulary — a subject-bearing
			// doc takes the sealed whole-object path (store_subject.v).
			if subj := store_subject_attr(args[1]) {
				return store_put_doc_subject(mut ms, args[1], subj, canonical, hash)
			}
			if r := store_put_doc_wire(ms, args, args[1], hash) {
				return r
			}
			if owc := store_objwire_client(ms) {
				// cx-store:// object wire: decompose locally, push only the missing
				// objects, advance the ref. Same store-key as every other substrate.
				sk := owc.push_doc(canonical, ms.model) or {
					// #212 Defect A: a 403/401 on the object wire is an auth failure,
					// not integrity corruption — store_integrity_err asks the record.
					return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
				}
				return store_str(sk)
			}
			if store_remote_active(ms) {
				// Content-addressed PUT is idempotent (same hash = same bytes);
				// dedup is implicit. No local docs map for a remote store.
				perr := store_remote_put(ms.remote, hash, canonical)
				if is_err_value(perr) {
					return perr
				}
				return store_str(hash)
			}
			apt = ap_put(ms, 0, apt)
			if apt > 0 {
				stdatomic.add_u64(&g_ap_put_n, 1)
				g_ap_put_t = apt
			}
			// store.md §11.1: a table document's columns beside its text
			if store_tc_put_p(mut ms, hash, canonical, args[1], prep) or {
				return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
			}
			{
				// P27X (CX_2037_APPHOLD): a cxpack store reads no record text
				// (its live graph is the source of truth, store_append) — not
				// built under the lock for an append's put
				rec := if (!isnil(prep.pre) && prep.pre.graph.built && ms.backend == 'cxpack')
					|| prep.no_text {
					''
				} else {
					store_doc_record(hash, canonical)
				}
				store_append(mut ms, rec) or {
					return store_persist_err(ms, err.msg())
				}
			}
			if apt > 0 && g_ap_put_t > apt {
				apt = g_ap_put_t
			}
			ap_put(ms, 4, apt)
			return store_str(hash)
		}
		'store-put-docs' {
			// cx-platform-store#26: the bulk write (store_put_docs.v)
			return store_put_docs_run(args, []PutPrep{})
		}
		'store-put-doc-text' {
			// Text doc-I/O (#78, the store's text doc wire): store a doc given as canonical/parseable
			// TEXT rather than a node. Canonicalizes to the STRICT canonical form
			// (spec/core/canonical.md §1.2/§1.4 — the store's Tier-1 identity): this
			// resolves §2.8 anchor/alias/merge structure, strips comments, and
			// normalizes unordered map keys, so the store-key + dedup match `cx hash`
			// and two docs differing only in data-sharing get one key. (render_canonical
			// is the runtime VALUE renderer and does not resolve aliases — using it here
			// gave an aliased doc the wrong key.)
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			if ms.read_only {
				return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
			}
			text := store_arg_str(args[1]) or { return none }
			parsed := cx.parse(text) or {
				return store_integrity_err(ms,
					'E_STORE_INTEGRITY_MISMATCH: undecodable doc text: ${err.msg()}')
			}
			// RULED: CO-2 (#975): put-doc-text stores a PARSED document (the
			// canonicalization below proves it), so the effect boundary applies
			// exactly as for put-doc — this is not an opaque byte write.
			if !(args.len > 2 && errs_permitted_node(args[2])) {
				for pel in parsed.elements {
					if hit := find_err_at_rest(pel) {
						return err_boundary_refusal('store document write', hit)
					}
				}
			}
			if parsed.elements.len == 0 {
				return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: empty doc text')
			}
			if ms.backend == 'columnar' && ms.columnar_schema != '' {
				if v := store_columnar_schema_violation(ms, parsed) {
					return v
				}
			}
			for vel in parsed.elements {
				if vrej := vis_put_check(ms, vel) {
					return vrej
				}
			}
			// cx-platform-store#25: a text that parses to ONE element, with no
			// prolog and no doctype, that no strict-canonical pass rewrites
			// (cx_node_hash_doc, cx-core-data#74) has its address and its
			// strict-canonical bytes from the parse above — the text lane parsed
			// it twice more (cx_text_canonical's own parse, then
			// store_put_canonical's parse of the canonical bytes), ~0.9 % of a
			// put at `full`. The object graph is built from the same parse, as
			// put-doc builds it from its node's (store_put_text_lane_test.v: the
			// key, the canonical bytes and the graph's root are the text lane's).
			// Any other text takes the text lane, as before.
			mut canonical, mut hash := store_put_text_lane(parsed)
			lane := hash != ''
			if !lane {
				canonical = cx.cx_text_canonical(text) or {
					return store_integrity_err(ms,
						'E_STORE_INTEGRITY_MISMATCH: undecodable doc text: ${err.msg()}')
				}
				// the key is the address of the strict-canonical bytes — cx_text_hash
				// of the text by its definition — taken from them as they are, not
				// through a second parse and canonicalization of them (canonical.md
				// §11.4: canonicalization is idempotent; cx-platform-store#25)
				hash = cx.cx_tag_address(cx.cx_default_hash_algo, sha256.sum256(canonical.bytes()).hex())
			}
			// Stream 20 (#692): reserved subject vocabulary (store_subject.v).
			if parsed.elements.len > 0 {
				if subj := store_subject_attr(parsed.elements[0]) {
					return store_put_doc_subject(mut ms, parsed.elements[0], subj,
						canonical, hash)
				}
			}
			if parsed.elements.len == 1 {
				if r := store_put_doc_wire(ms, args, parsed.elements[0], hash) {
					return r
				}
			}
			if owc := store_objwire_client(ms) {
				// cx-store:// object wire (text-body store HTTP server's enabling verb too).
				sk := owc.push_doc(canonical, ms.model) or {
					// #212 Defect A: a 403/401 on the object wire is an auth failure,
					// not integrity corruption — store_integrity_err asks the record.
					return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
				}
				return store_str(sk)
			}
			if store_remote_active(ms) {
				perr := store_remote_put(ms.remote, hash, canonical)
				if is_err_value(perr) {
					return perr
				}
				return store_str(hash)
			}
			if store_put_canonical_doc(mut ms, hash, canonical, lane, parsed) or {
				return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
			}
			{
				store_append(mut ms, store_doc_record(hash, canonical)) or {
					return store_persist_err(ms, err.msg())
				}
			}
			return store_str(hash)
		}
		'store-get-doc-text' {
			// Text doc-I/O (#78, the store's text doc wire): return the stored canonical TEXT for a
			// hash (vs get-doc which returns the parsed node), or the absence
			// channel () on a miss — never null, never an [err] (§9.1.2.1).
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			hash := store_arg_str(args[1]) or { return none }
			if serr := store_addr_shape_err(hash) {
				return serr
			}
			if hash in ms.erased_lazy {
				// cx-platform-store#115 S3: the open left this tombstone unread
				store_erased_tomb(mut ms, hash) or { return store_lazy_err(mut ms, err.msg()) }
			}
			if tomb := ms.erased[hash] {
				// #720 item 1 (erasure_compliance §6): the text form answers the
				// tombstone's canonical text VERBATIM — §7b wire parity with the
				// XSP get arm; never absence, never the not-found fault.
				return store_str(tomb)
			}
			if store_root_is_blob(ms, hash) {
				// F1': an OPAQUE document is not readable through the structured
				// verbs — its bytes are not canonical doc text. One typed refusal
				// on every model (never model-divergent, never silent bytes).
				return mk_err('cx-err:CXER0100',
					'E_OPERAND_KIND: ${hash} is an opaque document (raw-byte identity) — read it with get-blob')
			}
			if owc := store_objwire_client(ms) {
				// cx-store:// object wire: resolve the ref over the wire (a miss is
				// absence, §9.1.2.1), then rebuild the doc from the daemon's objects.
				// A 403 on the ref read is an auth failure, not absence (#212).
				root := owc.resolve_ref(hash) or {
					if ae := store_objwire_err(mut ms) {
						return ae
					}
					return store_empty()
				}
				text := owc.reconstruct(root, ms.model) or {
					return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
				}
				return store_str(text)
			}
			if store_remote_active(ms) {
				t, gerr, gok := store_remote_get(ms.remote, hash)
				if gok {
					return store_str(t)
				}
				// not-found → absence; any other transport error propagates.
				if gerr.is_element() && gerr.element().name == 'err' {
					if c := http_attr(gerr.element(), 'code') {
						if c == 'cx-err:CXER1121' {
							return store_empty()
						}
					}
				}
				return gerr
			}
			if !store_doc_present(ms, hash) {
				return store_empty()
			}
			text := store_doc_text(ms, hash) or {
				// #213 / cx-platform-store#116 / #120: store_read_err_node asks
				// store_miss_err first.
				return store_read_err_node(mut ms, err.msg())
			}
			return store_str(text)
		}
		'store-get-doc' {
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			key0 := store_arg_str(args[1]) or { return none }
			// store.md §6.7 (#801): `<hash>@<class>` reads the class corpus;
			// a class-corpus address this handle served resolves the same way.
			mut hash, mut vcls := vis_split_key(key0)
			if vcls == '' && ms.vis_on {
				if d := ms.vis_derived[key0] {
					hash, vcls = vis_split_key(d)
				}
			}
			mut vclass := VisClass{}
			if vcls != '' {
				vclass = vis_class_arg(ms, vcls) or { return mk_err(vis_err_class, err.msg()) }
			}
			if serr := store_addr_shape_err(hash) {
				return serr
			}
			if hash in ms.erased_lazy {
				store_erased_tomb(mut ms, hash) or { return store_lazy_err(mut ms, err.msg()) }
			}
			if tomb := ms.erased[hash] {
				// #720 item 1 (erasure_compliance §6): a lawfully-shredded doc
				// is the THIRD answer of the get discriminator — the attributed
				// [erased] tombstone on the VALUE channel (§7b wire parity) —
				// never the not-found fault (erased ≠ never-existed ≠ corrupt).
				tdoc := cx.parse(tomb) or {
					return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: tombstone unparseable for ${hash}')
				}
				if tdoc.elements.len > 0 {
					return tdoc.elements[0]
				}
				return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: empty tombstone for ${hash}')
			}
			if store_root_is_blob(ms, hash) {
				// F1': structured read of an opaque document — one typed refusal.
				return mk_err('cx-err:CXER0100',
					'E_OPERAND_KIND: ${hash} is an opaque document (raw-byte identity) — read it with get-blob')
			}
			// store.md §11.1: a table document's value is read through its checked columns —
			// no canonical pass over the text and no parse of its lists' text
			if vcls == '' && store_tc_keeps(ms) {
				if tcd := store_tc_digest(mut ms, hash) {
					return store_tc_get(mut ms, hash, tcd) or { store_integrity_err(ms, err.msg()) }
				}
			}
			mut text := ''
			if owc := store_objwire_client(ms) {
				// cx-store:// object wire: resolve the ref (miss → NOT_FOUND for the
				// node form), then rebuild from the daemon's objects. A 403 is an
				// auth failure, not not-found/integrity (#212).
				root := owc.resolve_ref(hash) or {
					if ae := store_objwire_err(mut ms) {
						return ae
					}
					return mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: ${hash}')
				}
				text = owc.reconstruct(root, ms.model) or {
					return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
				}
			} else if store_remote_active(ms) {
				t, gerr, ok := store_remote_get(ms.remote, hash)
				if !ok {
					return gerr
				}
				text = t
			} else {
				if !store_doc_present(ms, hash) {
					return mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: ${hash}')
				}
				// cx-platform-store#174 (C1): an object-graph document answers the tree its
				// objects load to — no render, no rehash through text, no parse
				if tree := store_get_doc_tree(ms, hash) {
					if vcls != '' {
						p, _, changed := vis_project_store(ms, &vclass, tree)
						if changed {
							ph := cx.cx_node_hash(p) or { '' }
							if ph != '' {
								ms.vis_derived[ph] = hash + '@' + vcls
							}
						}
						return p
					}
					return tree
				}
				text = store_doc_text(ms, hash) or {
					// #213: an s3 object read denied mid-session is an auth/transport
					// failure, not corruption — store_read_err_node asks
					// store_miss_err first (cx-platform-store#116 / #120).
					return store_read_err_node(mut ms, err.msg())
				}
			}
			rehash := cx.cx_text_hash(text) or {
				return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${hash}')
			}
			if rehash != hash {
				return store_integrity_err(ms,
					'E_STORE_INTEGRITY_MISMATCH: stored ${hash} rehashes to ${rehash}')
			}
			parsed := cx.parse(text) or {
				return store_integrity_err(ms,
					'E_STORE_INTEGRITY_MISMATCH: undecodable doc at ${hash}')
			}
			if parsed.elements.len > 0 {
				if vcls != '' {
					p, _, changed := vis_project_store(ms, &vclass, parsed.elements[0])
					if changed {
						ph := cx.cx_node_hash(p) or { '' }
						if ph != '' {
							ms.vis_derived[ph] = hash + '@' + vcls
						}
					}
					return p
				}
				return parsed.elements[0]
			}
			return store_null()
		}
		'store-list-docs' {
			ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			if store_remote_active(ms) {
				hashes, lerr, ok := store_remote_list(ms.remote)
				if !ok {
					return lerr
				}
				mut ritems := []cx.Node{}
				for h in hashes {
					ritems << store_str(h)
				}
				return store_seq(ritems)
			}
			mut items := []cx.Node{}
			for h in store_root_keys(ms) {
				items << store_str(h)
			}
			return store_seq(items)
		}
		'store-iter-docs' {
			ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			{
				mut mc := unsafe { ms }
				stdatomic.add_u64(&mc.iter_docs_calls, 1)
			}
			// §3.4: yields [hash $h doc $d] element pairs. mem:// is
			// bounded, so eager materialization keeps the same shape.
			mut items := []cx.Node{}
			if store_remote_active(ms) {
				// store service tier: a dedicated server-side iter op — one round
				// trip, server-authoritative order, the doc objects decoded from the
				// wire elements (NOT a client-side list+get reassembly).
				if service_scheme(ms.remote.scheme) {
					return store_remote_iter(ms.remote)
				}
				// Generic byte-source backends (s3/http) have no iter op;
				// reassemble the [entry hash="H" <doc>] sequence via list + get.
				hashes, lerr, ok := store_remote_list(ms.remote)
				if !ok {
					return lerr
				}
				for h in hashes {
					t, gerr, gok := store_remote_get(ms.remote, h)
					if !gok {
						return gerr
					}
					items << cx.mk_element(cx.Element{
						name:  'entry'
						attrs: [
							cx.Attribute{
								name:  'hash'
								value: cx.sv_of(h)
							},
						]
						items: [store_decode_doc(t)]
					})
				}
				return store_seq(items)
			}
			for h in store_root_keys(ms) {
				if store_root_is_blob(ms, h) {
					// F1': opaque documents are not structured docs — iteration
					// yields structured entries only (list-docs still lists every
					// key; get-blob is the opaque read).
					continue
				}
				doc_node := store_doc_node(ms, h) or {
					// cx-platform-store#120 / #125: store_integrity_err asks the failed fetch.
					return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
				}
				items << cx.mk_element(cx.Element{
					name:  'entry'
					attrs: [
						cx.Attribute{
							name:  'hash'
							value: cx.sv_of(h)
						},
					]
					items: [doc_node]
				})
			}
			return store_seq(items)
		}
		'store-exists' {
			ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			hash := store_arg_str(args[1]) or { return none }
			if serr := store_addr_shape_err(hash) {
				return serr
			}
			if store_remote_active(ms) {
				present, herr, ok := store_remote_has(ms.remote, hash)
				if !ok {
					return herr
				}
				return store_bool(present)
			}
			return store_bool(store_doc_present(ms, hash))
		}
		'store-delete-doc' {
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			if ms.read_only {
				return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
			}
			hash := store_arg_str(args[1]) or { return none }
			if serr := store_addr_shape_err(hash) {
				return serr
			}
			if store_remote_active(ms) {
				deleted, derr, ok := store_remote_delete(ms.remote, hash)
				if !ok {
					return derr
				}
				return store_bool(deleted)
			}
			if store_doc_present(ms, hash) {
				// cx-platform-store#181 step 2: a journal payload document (its root names what
				// it is) in a store that holds journals — its erasure count goes up and is
				// durable BEFORE the document goes (PRE-READ design-store151q (S2-1)); a delete
				// that then fails takes it back. Under the op lock: a documents-mode append
				// reads the count and puts its entry under it, so none lands between the two
				store_lock_enter(mut ms)
				defer {
					store_lock_exit(mut ms)
				}
				mut jsid := -1
				mut jbefore := 0
				if sid := store_handle_of(args[0]) {
					if jrun_store_holds_journal(sid) && jrun_docs_payload(sid, hash) {
						jbefore = jrun_docs_erase_begin(sid, hash) or {
							return store_persist_err(ms, err.msg())
						}
						jsid = sid
					}
				}
				store_delete_local(mut ms, hash)
				// store.md §11.1: the columns go with their document
				if store_tc_keeps(ms) {
					store_lock_enter(mut ms)
					store_tc_forget(mut ms, hash)
					store_lock_exit(mut ms)
				}
				// #291: deletion rides the same O(1) append path as puts — a T
				// (tombstone) record — instead of a whole-snapshot rewrite per
				// delete. Durable-on-return like every other append (a failed
				// write raises); the tombstone counts toward store_append's
				// redundancy measure, so a delete-heavy log still folds back to
				// a snapshot. Non-file backends flush through store_append
				// exactly as store_persist did (cxpack keeps its own manifest
				// tombstones).
				store_append(mut ms, store_tombstone_record(hash)) or {
					if jsid >= 0 {
						jrun_docs_erase_undo(jsid, hash, jbefore)
					}
					return store_persist_err(ms, err.msg())
				}
				return store_bool(true)
			}
			// cx-platform-store#176: a laned journal payload is a run frame's bytes,
			// not a document — deleting it by its address erases it all the same
			if sid := store_handle_of(args[0]) {
				erased := jrun_erase_payload(sid, hash) or {
					return store_persist_err(ms, err.msg())
				}
				return store_bool(erased)
			}
			return store_bool(false)
		}
		'store-modify-doc' {
			return store_modify_doc(args)
		}
		'store-put-blob' {
			// F1' (RULED 2026-08-08): the OPAQUE-document surface — identity =
			// hash of the RAW bytes as given; byte-exact round-trip; no
			// canonicalization ever (CX code, images, plain text).
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			if ms.read_only {
				return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
			}
			// store.md §10.1 (cx-platform-store#200): a `durability` opt names the put's
			// level or refuses before anything stages, as put-doc's does
			if drej := store_commit_level_check(args, 2) {
				return drej
			}
			// cx-platform-store#13: a bytes value is stored as its OCTETS — the
			// key is their SHA-256 and get-blob reads them back — never as
			// its 0x… image (a bytes scalar holds that image as its string
			// value, so the string reader alone stored the literal: twice the
			// size, another address, garbage to every parser).
			raw := if args[1].is_scalar_node() && args[1].scalar_kind() == .bytes_type {
				code.scalar_octets(args[1], args[1].scalar_value()).bytestr()
			} else {
				store_arg_str(args[1]) or { return none }
			}
			// S6: the SERVICE wires carry the pair as profile verbs — a local
			// mirror write against a cx-store(+xsp):// handle would be the
			// silent-partial anti-pattern (the daemon never sees the blob).
			if ms.remote != unsafe { nil } && ms.remote.scheme.starts_with('cx-store') {
				return store_remote_blob_put(ms.remote, raw)
			}
			key := store_put_blob_local(mut ms, raw) or {
				return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: blob put: ${err.msg()}')
			}
			if lvl := store_commit_level_opt(args, 2) {
				store_note_commit_level(mut ms, lvl)
			}
			store_append(mut ms, store_blob_record(key, raw)) or {
				return store_persist_err(ms, err.msg())
			}
			return store_str(key)
		}
		'store-get-blob' {
			ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			key := store_arg_str(args[1]) or { return none }
			if serr := store_addr_shape_err(key) {
				return serr
			}
			if ms.remote != unsafe { nil } && ms.remote.scheme.starts_with('cx-store') {
				return store_remote_blob_get(ms.remote, key)
			}
			raw := store_get_blob_local(ms, key) or {
				if err.msg().contains('INTEGRITY') {
					return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
				}
				return mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: no blob at ${key}')
			}
			return store_blob_value(raw)
		}
		'store-query' {
			return store_query(args)
		}
		'store-source' {
			return store_source(args)
		}
		'store-columns' {
			// store.md §6.2 (cx-platform-store#93): the rows' attributes as typed columns
			return store_columns(args)
		}
		'store-facets' {
			// store.md §6.5b (cx-platform-store#44)
			return store_facets(args)
		}
		'store-get-alias-doc' {
			// store.md §6.2 (cx-platform-store#61): the document an alias names,
			// one round trip on a cx-store:// handle
			return store_get_alias_doc(args)
		}
		'store-query-count' {
			// store.md §6.5c (cx-platform-store#62/#65)
			return store_query_count(args)
		}
		'store-sql-plan' {
			// store.md §6.6: the planar comprehension a SQL SELECT reads as
			return store_sql_plan_builtin(args)
		}
		'store-capabilities' {
			ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			writable := !ms.read_only
			return cx.mk_element(cx.Element{
				name:  'map'
				attrs: [
					cx.Attribute{
						name:  'read'
						value: cx.sv_of(true)
					},
					cx.Attribute{
						name:  'write'
						value: cx.sv_of(writable)
					},
					cx.Attribute{
						name:  'list'
						value: cx.sv_of(true)
					},
					cx.Attribute{
						name:  'backend'
						value: cx.sv_of(store_substrate_name(ms))
					},
					cx.Attribute{
						name:  'url'
						value: cx.sv_of(ms.url)
					},
					cx.Attribute{
						name:  'compression'
						value: cx.sv_of(ms.compression)
					},
					cx.Attribute{
						name:  'encoding'
						value: cx.sv_of(ms.encoding)
					},
				]
			})
		}
		'store-close' {
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			// cx-platform-store#225 S1: the close runs under the store's op-lock. A background fold
			// worker commits under it (fold_commit -> reopen_packs reads b.packs across a stat/open
			// per path), and the last handle's release empties b.packs; through
			// store_stdlib_builtin_inner (no funnel, no lock) the two met and the worker indexed an
			// empty set. Re-entrant: the funnel's and the daemon's callers nest (depth++).
			store_lock_enter(mut ms)
			// #628: retire THIS handle (its id reports CXER1130 from now on)
			// and decrement the share refcount; the live store closes only
			// when the last handle goes. Retirement stops a closed handle from
			// silently operating via a sibling's live view.
			if hid := store_handle_of(args[0]) {
				if ms.open_count <= 1 {
					ms.closing_ids = jrun_store_ids(ms)
				}
				mut l := unsafe { g_store_reg_lock }
				l.@lock()
				mut reg := store_reg()
				// cx-platform-store#191: the slot is cleared before the delete, which leaves
				// the value word in the map's dense array
				if hid in reg.stores {
					reg.stores[hid] = unsafe { nil }
					reg.stores.delete(hid)
				}
				reg.closed[hid] = true
				ms.open_count--
				l.unlock()
			} else {
				ms.open_count--
			}
			// cx-platform-store#14/#26: the LAST handle on a local columnar
			// store commits its delta log as a part, so a closed store's parts
			// are the whole collection (what an outside reader sees). The
			// records were already durable in the log, so a failed commit loses
			// nothing: the close completes and raises.
			mut close_err := ''
			if ms.open_count <= 0 && ms.append_held && !ms.read_only {
				close_err = store_held_write(mut ms)
			}
			if ms.open_count <= 0 && store_columnar_pending(ms) && !ms.read_only {
				$if cxstore_columnar ? {
					store_columnar_flush(mut ms) or { close_err = err.msg() }
				}
			}
			if ms.open_count <= 0 {
				// cx-platform-store#26: the bulk session's collector term goes back
				store_bulk_gc_release(mut ms)
				// https://github.com/cx-home/v/issues/125 S1b-S: and the journal append's floor
				store_jrn_gc_floor_release(mut ms)
				ms.put_lists = unsafe { nil } // cx-platform-store#99: the session's lists go with it
				store_put_pool_stop(mut ms) // cx-platform-store#99 P5: and its workers
				// cx-platform-store#26: a refs-level merge in flight is joined
				// and its file goes (no manifest names it)
				store_columnar_merge_drop(mut ms)
				store_lineage_merge_drop(mut ms)
				store_lineage_sweep_join(mut ms)
				// #784 S2b: a background checkpoint lands before the root goes;
				// #784 lever (2): so does a background seal
				store_ckpt_join(mut ms)
				store_ckpt_sweep_wait(ms)
				store_seal_join(mut ms) or {
					if close_err == '' {
						close_err = err.msg()
					}
				}
				// DUR-1: the background flusher stops with a last `full` flush
				store_bg_flush_stop(mut ms)
				// cx-platform-store#154 P19b: a log holding more sealed runs'
				// records than live bytes seals the rest and rotates
				// It is a seal job: its flushes are at the level a seal job of
				// this store takes (the commits' noted level, else the store's),
				// never `full` on its own (BGFL-1)
				store_jrun_dir_at_close(mut ms)
				// cx-platform-store#197 P5: a finished background seal is adopted; a running one
				// is not waited for, and its records stay in the log
				left := store_jrun_close_job(mut ms) or {
					if close_err == '' {
						close_err = err.msg()
					}
					false
				}
				if !left && store_jrun_close_seal_due(ms) {
					cxstore.sync_level_begin(store_take_job_level(mut ms, store_job_kind_seal))
					g_jrun_close_seals++
					ms.close_sealing = true
					store_cxpack_seal_log(mut ms) or {
						if close_err == '' {
							close_err = err.msg()
						}
					}
					ms.close_sealing = false
					cxstore.sync_level_end()
				}
				ms.closing_ids = []int{}
				// cx-platform-store#60: no spare log outlives its store
				if ms.obj_pack != unsafe { nil } {
					ms.obj_pack.spare_drop()
				}
				$if cxstore_columnar ? {
					store_columnar_s3_cache_drop(mut ms)
				}
				// store.md §6.9: the stored full-text index goes beside the refs
				store_ft_index_persist(mut ms)
				// store.md §10.1: a clean close writes the stack filters' images
				store_sfilt_close(mut ms)
				ms.is_open = false
				// #1005: the LAST handle on this store releases the
				// cross-process writable-open guard, so the next process — or
				// the next open here — can have the root. Empty key for a
				// read-only or rootless open, which never took it.
				// cx-platform-store#154 P19c: the writer's last close gives the
				// log's reservation back, appended to in this open or not
				if ms.lock_key != '' && ms.obj_pack != unsafe { nil } && !ms.read_only {
					ms.obj_pack.active_log_give_back_writer()
				}
				store_root_unlock(ms.lock_key)
				ms.lock_key = ''
				// cx-platform-store#15: the pack backend's held-open (mmapped)
				// packs go with the last handle.
				if ms.obj_pack != unsafe { nil } {
					ms.obj_pack.release()
				}
				ms.manifest_log.close()
				store_lineage_close_drain(mut ms)
				ms.lineage_log.close()
				ms.rec_log.close()
				ms.manifest_made = false
				// cx-platform-store#152: a served store's session goes with its
				// last handle (a closed replicated journal kept it open)
				if ms.remote != unsafe { nil } {
					jrn_group_own_drop(ms.remote)
					xcl_hangup(ms.remote)
				}
			}
			store_lock_exit(mut ms)
			// https://github.com/cx-home/cx-platform-store/issues/226 S3: a caller that holds no
			// op-lock here (the daemon's, store_stdlib_builtin_inner) joins the fold worker now;
			// the funnel's joins it after its own exit
			store_close_fold_join(mut ms)
			if close_err != '' {
				return store_persist_err(ms, close_err)
			}
			return store_null()
		}
		'store-set-alias' {
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			// #645: a cx-store:// CLIENT routes the write to the daemon's
			// AUTHORITATIVE alias table over the `aliases-set` wire op — one
			// authority, so target-presence (CXER1121), gc pinning, and the pack
			// alias record all apply daemon-side. Byte-source remotes (http/
			// s3-doc) keep the honest CXER5012 refusal: there is no service
			// to ask (#264 posture unchanged for them).
			if store_remote_active(ms) {
				if owc := store_objwire_client(ms) {
					if ms.read_only {
						return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
					}
					// Stream 7 F5: same declaring-handle rule as the local arm —
					// the objwire alias_set here carries no expect=.
					if store_floor_declared(ms, 'linearizable-ref') {
						return cst_refusal('write', cst_atom('linearizable-ref'), ':linearizable-ref',
							'store:set-alias', store_guarantee_advert(ms), 'expect-less ref writes are last-writer-wins — this handle declared CAS-only ref advancement; use the expect= wire CAS',
							'')
					}
					alias := store_arg_str(args[1]) or { return none }
					hash := store_arg_str(args[2]) or { return none }
					if serr := store_addr_shape_err(hash) {
						return serr
					}
					st, abody, tok := owc.alias_set(alias, hash)
					if !tok {
						return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: aliases-set on ${ms.url}')
					}
					if st != 200 {
						// cx-platform-store#188: the daemon's refusal of a run-lane stream's
						// alias is answered as it stands, on every wire
						if lane := svc_lane_refusal_of(abody) {
							return lane
						}
					}
					match st {
						200 { return store_null() }
						404 { return mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: alias target ${hash}') }
						409 { return mk_err('cx-err:CXER1114', 'E_STORE_REF_CONFLICT: alias ${alias} moved') }
						401, 403 { return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: aliases-set on ${ms.url} (status ${st})') }
						429 { return mk_err('cx-err:CXER1132', 'E_STORE_RATE_LIMITED: aliases-set on ${ms.url}') }
						else { return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: aliases-set on ${ms.url} (status ${st})') }
					}
				}
				return mk_err('cx-err:CXER5012',
					'E_XSP_STORE_UNSUPPORTED: set-alias — this remote is a byte source with no store service; aliases are local-registry state (discover remotely via store-query pushdown)')
			}
			if ms.read_only {
				return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
			}
			// Stream 7 F5 (L122 :linearizable-ref): a declaring handle makes
			// expect-less ref writes ERRORS — set-alias is silent LWW under a
			// second writer; the sanctioned moves are branch (fast-forward
			// guarded) and the wire expect= CAS forms.
			if store_floor_declared(ms, 'linearizable-ref') {
				return cst_refusal('write', cst_atom('linearizable-ref'), ':linearizable-ref',
					'store:set-alias', store_guarantee_advert(ms), 'expect-less ref writes are last-writer-wins — this handle declared CAS-only ref advancement; use branch (fast-forward) or the expect= wire CAS',
					'')
			}
			alias := store_arg_str(args[1]) or { return none }
			hash := store_arg_str(args[2]) or { return none }
			if serr := store_addr_shape_err(hash) {
				return serr
			}
			// the target may be a structured doc or an opaque blob (F1') — both
			// live in doc_order under their own hash rule, one presence check.
			if !store_doc_present(ms, hash) {
				return mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: alias target ${hash}')
			}
			// computation/<addr> is the stream-5 result-cache namespace
			// (L106): admission validates fail-loud — record identity +
			// fn purity + result cacheability (store_computation.v). The
			// daemon's aliases-set wire op routes through this same arm,
			// so one authority holds on every surface.
			if alias.starts_with('computation/') {
				if refusal := store_computation_admission_check(ms, alias, hash) {
					return refusal
				}
			}
			store_alias_set_local(mut ms, alias, hash)
			store_append(mut ms, store_alias_record(alias, hash)) or {
				return store_persist_err(ms, err.msg())
			}
			return store_null()
		}
		'store-get-alias' {
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			if store_remote_active(ms) {
				// #645: resolve against the daemon's alias table over the `aliases`
				// wire op. The answer carries EXPLICIT per-name presence, so an
				// absent alias is a server-asserted absence () — the #264
				// miss-vs-absence concern is answered by the wire, not assumed.
				if owc := store_objwire_client(ms) {
					alias := store_arg_str(args[1]) or { return none }
					hash, present, tok := owc.alias_get(alias)
					if !tok {
						if e := store_objwire_err(mut ms) {
							return e
						}
						return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: aliases on ${ms.url}')
					}
					if present {
						return store_str(hash)
					}
					return store_empty() // server-asserted miss → absence (§9.1.2)
				}
				return mk_err('cx-err:CXER5012',
					'E_XSP_STORE_UNSUPPORTED: get-alias — this remote is a byte source with no store service to ask; a remote miss would be indistinguishable from absence, so the op refuses instead (#264)')
			}
			alias := store_arg_str(args[1]) or { return none }
			if target := store_alias(ms, alias) {
				return store_str(target)
			}
			return store_empty() // §9.1.2: alias miss → absence, not null
		}
		'store-list-aliases' {
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			// cx-platform-store#22 (§6.2): {prefix: P} lists only the aliases
			// whose name starts with P, sorted by name
			mut prefix := ''
			mut by_prefix := false
			if args.len > 1 {
				if pv := jrn_map_get_node(args[1], 'prefix') {
					prefix = store_arg_str(pv) or {
						return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: list-aliases prefix must be a string')
					}
					by_prefix = true
				}
			}
			if store_remote_active(ms) {
				// #645: list from the daemon's authoritative table (server order),
				// same [alias name=… hash=…] shape as the local listing.
				if owc := store_objwire_client(ms) {
					pairs := owc.alias_list_prefix(prefix) or {
						if e := store_objwire_err(mut ms) {
							return e
						}
						return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: aliases on ${ms.url}')
					}
					mut ritems := []cx.Node{}
					mut sel := pairs.filter(it.len == 2 && it[0].starts_with(prefix))
					if by_prefix {
						sel.sort_with_compare(fn (a &[]string, b &[]string) int {
							return compare_strings((*a)[0], (*b)[0])
						})
					}
					for p in sel {
						ritems << cx.mk_element(cx.Element{
							name:  'alias'
							attrs: [
								cx.Attribute{
									name:  'name'
									value: cx.sv_of(p[0])
								},
								cx.Attribute{
									name:  'hash'
									value: cx.sv_of(p[1])
								},
							]
						})
					}
					return store_seq(ritems)
				}
				return mk_err('cx-err:CXER5012',
					'E_XSP_STORE_UNSUPPORTED: list-aliases — this remote is a byte source with no store service; catalog discovery over the wire is store-query pushdown (pkg-catalog composes it)')
			}
			mut items := []cx.Node{}
			if by_prefix {
				// a range of the cold tier's sorted index plus the hot matches
				mut sel := store_alias_prefixed(ms, prefix)
				sel.sort_with_compare(fn (a &[]string, b &[]string) int {
					return compare_strings((*a)[0], (*b)[0])
				})
				for pair in sel {
					items << cx.mk_element(cx.Element{
						name:  'alias'
						attrs: [
							cx.Attribute{
								name:  'name'
								value: cx.sv_of(pair[0])
							},
							cx.Attribute{
								name:  'hash'
								value: cx.sv_of(pair[1])
							},
						]
					})
				}
				return store_seq(items)
			}
			for a in store_alias_names(ms) {
				items << cx.mk_element(cx.Element{
					name:  'alias'
					attrs: [
						cx.Attribute{
							name:  'name'
							value: cx.sv_of(a)
						},
						cx.Attribute{
							name:  'hash'
							value: cx.sv_of(store_alias(ms, a) or { '' })
						},
					]
				})
			}
			return store_seq(items)
		}
		'store-delete-alias' {
			mut ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			// #645: deletion is deliberately NOT carried on the wire (no live
			// consumer; the wire carries `aliases`/`aliases-set` only). On any
			// remote handle the local alias map is dead state, so mutating it
			// and answering true/false would lie — refuse honestly instead
			// (the #264 posture).
			if store_remote_active(ms) {
				return mk_err('cx-err:CXER5012',
					'E_XSP_STORE_UNSUPPORTED: delete-alias is not carried on the store HTTP wire (#645 carries aliases/aliases-set); delete on the daemon side')
			}
			if ms.read_only {
				return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
			}
			// Stream 7 F5: a ref delete is an expect-less ref write (there is
			// no expect-bearing delete) — a declaring handle refuses it.
			if store_floor_declared(ms, 'linearizable-ref') {
				return cst_refusal('write', cst_atom('linearizable-ref'), ':linearizable-ref',
					'store:delete-alias', store_guarantee_advert(ms), 'ref deletion has no expect= form — this handle declared CAS-only ref advancement',
					'')
			}
			alias := store_arg_str(args[1]) or { return none }
			if store_alias_delete_local(mut ms, alias) {
				// #298: alias removal rides the same O(1) append path as set-alias
				// — an X (alias tombstone) record — instead of a whole-snapshot
				// rewrite per delete (the #291 contract on the alias plane:
				// durable-on-return, counted by the compaction redundancy measure,
				// folded at snapshot; non-file backends flush through store_append
				// exactly as store_persist did).
				store_append(mut ms, store_alias_tombstone_record(alias)) or {
					return store_persist_err(ms, err.msg())
				}
				return store_bool(true)
			}
			return store_bool(false)
		}
		'store-migrate' {
			return store_migrate(args)
		}
		'store-clone' {
			return store_clone(args)
		}
		'store-push' {
			return store_push(args)
		}
		'store-pull' {
			return store_pull(args)
		}
		'store-pull-report' {
			return store_pull_report(args)
		}
		'store-fetch' {
			return store_fetch(args)
		}
		'store-status' {
			return store_status(args)
		}
		'store-mounts' {
			// #248 (the retired store protocol page §3.12): daemon-level mount enumeration — inherently a
			// service-tier op (a local handle IS its only store; there is no daemon
			// to enumerate), so it requires a cx-store:// handle and fails honestly
			// otherwise. The server enforces admin RBAC + tenant filtering.
			if args.len < 1 {
				return mk_err('cx-err:CXER0108', 'E_ARG: mounts expects ($store)')
			}
			ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			if store_remote_active(ms) && service_scheme(ms.remote.scheme) {
				return store_remote_admin(ms.remote, 'mounts')
			}
			return mk_err('cx-err:CXER5012',
				'E_XSP_STORE_UNSUPPORTED: mounts is a daemon-level op — it requires a cx-store:// service-tier handle')
		}
		'store-config-reload' {
			// #251 (the retired store protocol page §3.13): daemon-level runtime config reload — like mounts,
			// inherently service-tier (a local handle has no daemon config), so it
			// requires a cx-store:// handle and fails honestly otherwise. The daemon
			// re-reads its OWN config source (nothing rides the wire) and enforces
			// admin RBAC; refusals surface as CXER1711/1712 verbatim.
			if args.len < 1 {
				return mk_err('cx-err:CXER0108', 'E_ARG: config-reload expects ($store)')
			}
			ms, errn, ok := store_get_open(args[0])
			if !ok {
				return errn
			}
			if store_remote_active(ms) && service_scheme(ms.remote.scheme) {
				return store_remote_admin(ms.remote, 'config-reload')
			}
			return mk_err('cx-err:CXER5012',
				'E_XSP_STORE_UNSUPPORTED: config-reload is a daemon-level op — it requires a cx-store:// service-tier handle')
		}
		'store-group-change' {
			// cx-private#784 S2 (distributed_store §5.2): a replication group's
			// voter change, at its leaseholder over the store wire
			return store_group_change(args)
		}
		'store-group-move' {
			// cx-private#784 S3 (distributed_store §5.4): an aggregate's
			// ownership moved to another group while it takes writes
			return store_group_move(args)
		}
		'store-shred-reach' {
			// cx-private#2035 row D3: an erasure across every daemon holding
			// the aggregate, reported per substrate in the placement journal
			return store_shred_reach(args)
		}
		'store-register-replica' {
			// cx-private#2035 row D3: an offline replica named in the placement
			return store_register_replica(args)
		}
		'store-replica-pull' {
			// cx-private#2035 row D3: a replica's pull runs the group's erasures
			// on its own store and reports them in the placement
			return store_replica_pull(args)
		}
		'store-shred-reach-check' {
			// cx-private#2035 row D3: the scheduled pass — re-asks the pending
			// daemons, alerts a substrate unreported 24 h after its erasure
			return store_shred_reach_check(args)
		}
		'store-cold-copy' {
			// cx-private#2035 row D3: a sealed cold copy of an aggregate, named
			// in the placement so a shred crypto-shreds and deletes it
			return store_cold_copy(args)
		}
		'store-group-replica-move' {
			// cx-private#784 S5 (distributed_store §5.4): a group's replica
			// moved from one node to another while it takes writes
			return store_group_replica_move(args)
		}
		'store-placement-split' {
			// cx-private#784 S5 (distributed_store §5.4): every slot split in two
			return store_placement_split(args)
		}
		'store-rebalance' {
			// cx-private#784 §4.6 (distributed_store §5.4): the rebalancer
			return store_rebalance(args)
		}
		'store-group-restore' {
			// cx-platform-store#18 window 8 (distributed_store §5.2): a
			// group's backup applied to an empty store up to a head-set
			return store_group_restore(args)
		}
		'store-group-transfer' {
			// cx-platform-store#18 window 6 (distributed_store §5.2): the
			// group's lease moved to another voter over the store wire
			return store_group_transfer(args)
		}
		'store-serve-local' {
			return store_serve_local(args)
		}
		'store-principal-opts' {
			return store_principal_opts(args)
		}
		'store-log' {
			return store_log(args)
		}
		'store-verify' {
			return store_verify(args)
		}
		'store-gc' {
			return store_gc(args)
		}
		'store-prune' {
			return store_prune(args)
		}
		'store-rotate-kek' {
			return store_rotate_kek(args)
		}
		'store-reconcile' {
			// stream 9 (#681, L175/L176): the enforcing twin — raises
			// CXER5053 carrying every [conflict] iff the report says
			// ok=false (the agreement law).
			return store_reconcile_impl(args, true)
		}
		'store-reconcile-report' {
			return store_reconcile_impl(args, false)
		}
		'store-diff' {
			return store_diff(args)
		}
		'store-branch' {
			return store_branch(args)
		}
		'store-branch-force' {
			return store_branch_force(args)
		}
		else {
			return none
		}
	}
}

// store_decode_doc parses a stored canonical doc text back to a node.
// store_follow_doc — store_doc_node of the document `key` for the indexes
// that follow a write (the stored text index, each declared range index): the
// last tree one decoded is kept, so a write's document is read back once for
// all of them, not once an index (cx-platform-store#59, #60). A key is a
// content address, so its tree is the same for every reader.
fn store_follow_doc(ms &MemStore, key string) !cx.Node {
	mut m := unsafe { ms }
	if key != '' && m.doc_memo_key == key {
		return m.doc_memo
	}
	// cx-platform-store#57: a document this write put is followed from the
	// tree its object graph was built from — a content address names one tree
	if m.fresh.len > 0 {
		if t := m.fresh[key] {
			return t
		}
	}
	store_follow_reads++
	n := store_doc_node(ms, key)!
	m.doc_memo_key = key
	m.doc_memo = n
	return n
}

// store_follow_reads counts the documents the follows read back from the store
// (store_doc_node), the ones no write of the follow's had in hand
// (cx-platform-store#57; store_follow_fresh_57_test.v reads it)
__global store_follow_reads = u64(0)

// store_follow_fresh keeps `doc`, the tree a put just stored under `key`, for
// the indexes that follow the write (the stored text index once built, any
// declared range index); a store with neither keeps nothing
fn store_follow_fresh(mut ms MemStore, key string, doc cx.Document) {
	// a store with no op-lock runs no follow at a write's end (store_lock_exit)
	if doc.elements.len != 1 || ms.op_lock == unsafe { nil } {
		return
	}
	if (ms.ft_ix == unsafe { nil } || !ms.ft_ix.built) && ms.range_ix == unsafe { nil } {
		return
	}
	ms.fresh[key] = doc.elements[0]
}

// store_follow_done drops the trees once the write's follows ran, so no batch
// lives on past its write (cx-platform-store#58: the docs-put's collection)
fn store_follow_done(mut ms MemStore) {
	if ms.fresh.len > 0 {
		ms.fresh = map[string]cx.Node{}
	}
}

// store_order_moved — the store's live order changed other than by an append
// (store.md §6.5, §6.9: an index's folded prefix must be checked again)
fn store_order_moved(mut ms MemStore) {
	ms.order_epoch++
}

// store_order_unmoved — the index that folded at epoch `e` still holds a prefix
// of the order (no delete, reload or swap since)
@[inline]
fn store_order_unmoved(ms &MemStore, e u64) bool {
	return e == ms.order_epoch
}

// store_order_prefix_reads counts the positional reads an index makes to check
// that the order it folded is still a prefix of the store's (store.md §6.5,
// §6.9; cx-platform-store#59, #60: one or two a write, each able to rebuild a
// multi-level cold image's position table; store_order_epoch_test.v reads it)
__global store_order_prefix_reads = u64(0)

// store_order_prefix_is — the keys at positions 0 and n-1 of the store's order
// are `first` and `last` (an index's folded prefix still holds)
fn store_order_prefix_is(ms &MemStore, n int, first string, last string) bool {
	if store_counting {
		store_order_prefix_reads++
	}
	return store_root_keys_at(ms, [0, n - 1]) == [first, last]
}

// store_doc_decodes counts store_decode_doc's parses (cx-platform-store#59, #60: a write's
// index follows decoded its document once per index; store_follow_decode_test.v reads it)
__global store_doc_decodes = u64(0)

fn store_decode_doc(text string) cx.Node {
	if store_counting {
		store_doc_decodes++
	}
	parsed := cx.parse(text) or { return store_null() }
	if parsed.elements.len > 0 {
		return parsed.elements[0]
	}
	return store_null()
}

// store_modify_doc implements §3.6: fetch the doc at `hash`, apply the
// `action`, store the result as a NEW doc (content-addressed = immutable;
// the original is never deleted), return the new hash.
//
// SUBSET (first landing): the action verbs supported in the mem://
// backend are `[set-attr name=N value=V]`, `[remove-attr name=N]`,
// `[append CHILD…]`, and `[rename NEW]` on the doc root element. The full
// Layer-1 modify surface (path-targeted edits) is deferred to the
// integration suite; an unsupported action raises CXER0100.
fn store_modify_doc(args []cx.Node) ?cx.Node {
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	// store service tier: push the modify to the server (the local doc map is
	// EMPTY for a remote-backed handle, so a client-side modify would always
	// report NOT_FOUND). The server applies the action, content-addresses the
	// result, and returns the new hash. A backend without modify pushdown raises
	// CXER5012 rather than failing silently.
	if store_remote_active(ms) {
		if args.len < 3 {
			return mk_err('cx-err:CXER0108', 'E_ARG: modify-doc expects ($store, $hash, $action)')
		}
		rhash := store_arg_str(args[1]) or { return none }
		if serr := store_addr_shape_err(rhash) {
			return serr
		}
		raction := args[2]
		if !raction.is_element() {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: modify action must be an element')
		}
		// RULED: CO-2 (#975): the action's payload is the only vehicle by
		// which a modify can inject an [err] into a stored document — guard
		// it at the effect form, remote and local alike (opts = args[3]).
		if !(args.len > 3 && errs_permitted_node(args[3])) {
			if hit := find_err_at_rest(raction) {
				return err_boundary_refusal('store document write', hit)
			}
		}
		return store_remote_modify(ms.remote, rhash, render_canonical(raction))
	}
	if ms.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
	}
	hash := store_arg_str(args[1]) or { return none }
	if serr := store_addr_shape_err(hash) {
		return serr
	}
	if store_root_is_blob(ms, hash) {
		// F1': an opaque document has no structure to modify — one typed
		// refusal (delete + re-put-blob is the opaque edit).
		return mk_err('cx-err:CXER0100',
			'E_OPERAND_KIND: ${hash} is an opaque document (raw-byte identity) — modify-doc applies to structured documents only')
	}
	if !store_doc_present(ms, hash) {
		return mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: ${hash}')
	}
	doc_text := store_doc_text(ms, hash) or {
		return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
	}
	doc := store_decode_doc(doc_text)
	if !doc.is_element() {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: doc root is not an element')
	}
	root_el := doc.element()
	action := args[2]
	if !action.is_element() {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: modify action must be an element')
	}
	// RULED: CO-2 (#975): see the remote branch above — same guard, local path.
	if !(args.len > 3 && errs_permitted_node(args[3])) {
		if hit := find_err_at_rest(action) {
			return err_boundary_refusal('store document write', hit)
		}
	}
	act := action.element()
	// #134-1: an action MAY carry select="<cxpath>" to target nested child node(s)
	// instead of the document root. Same path subset as `query` (//name descendant,
	// /name direct-child; empty = the root element). #134-2: the `remove` action
	// deletes matched child node(s).
	mut sel := ''
	for a in act.attrs {
		if a.name == 'select' {
			sel = cx.scalar_value_str_public(a.value)
		}
	}
	el := store_modify_apply(root_el, sel.trim_space(), act) or {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: ${err.msg()}')
	}
	new_canonical := render_canonical(cx.mk_element(el))
	new_hash := cx.cx_text_hash(new_canonical) or {
		return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
	}
	if store_put_canonical(mut ms, new_hash, new_canonical) or {
		return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
	}
	{
		store_append(mut ms, store_doc_record(new_hash, new_canonical)) or {
			return store_persist_err(ms, err.msg())
		}
	}
	return store_str(new_hash)
}

// store_stdlib_builtin_env — env-aware store surface, consulted by the
// evaluator BEFORE the env-free chain (same tier as test/ft/log). Only
// `store-modify-doc` with a `[using FN]` action lands here: the FN closure
// must be applied with the evaluator env in scope (resolve_closure /
// invoke_closure — the SAME §8.10 engine behind [?modify]'s :using arm, no
// parallel lambda implementation). Every other store name/action returns
// none and falls through to the env-free chain unchanged.
fn store_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	// cx-platform-store#36 (store.md §6.1): a program's get-doc answers the
	// document on the program's value model — the stored text's lists as the
	// program's array and sequence markers, as [$cx:parse] answers them
	// (cx-private#1872) — so it is `=` to the document put. This env chain is
	// the program's door only; V callers of store_stdlib_builtin keep the data
	// form.
	if name == 'store-get-doc' {
		r := store_stdlib_builtin(name, args) or { return none }
		return code.codec_program_value(r)
	}
	// L99 (stream-2 W6): quoted planar queries + explain-query are
	// env-aware (source-ref handle names resolve against the CALLER's
	// bindings). Claims store-query only for the quoted form; CXPath
	// strings fall through to the env-free store_query below.
	if r := store_planar_query_env(name, args, mut env) {
		return r
	}
	if name != 'store-modify-doc' || args.len < 3 {
		return none
	}
	action := args[2]
	if !action.is_element() {
		return none
	}
	act := action.element()
	if act.name != 'using' {
		return none
	}
	return store_modify_doc_using(args, act, mut env)
}

// store_modify_doc_using (#141) — `modify-doc` with the §8.10 `[using FN]`
// action. store.md says modify-doc "applies a Layer-1 action", and
// bindings.md's Layer-1 action table includes `[using FN]` — one of the
// eleven §8.10 actions, so the store verb must accept it. Semantics per
// code.md §8.10: FN receives each selected node; its return value replaces
// the node (ANY kind — kind-shift allowed); a non-callable `using` value and
// an FN that fails to produce a value are both CXER0104, never a silent
// no-op. A lambda is NEVER pushed to a server: on a remote-backed handle
// this degrades to get → transform locally → put — the result is the same
// new content-addressed hash either way (docs are immutable).
fn store_modify_doc_using(args []cx.Node, act cx.Element, mut env MatchEnv) ?cx.Node {
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	// Resolve the closure operand FIRST — a non-callable value is a hard
	// CXER0104 on every backend, before any store I/O.
	mut resolved := ?Closure(none)
	for it in act.items {
		if c := resolve_closure(it, env) {
			resolved = c
			break
		}
	}
	closure := resolved or {
		return mk_err('cx-err:CXER0104',
			'E_USING_NOT_CALLABLE: modify-doc [using …] must be a [?fn] lambda')
	}
	// An attribute written AFTER the lambda is not an attribute: the reader
	// takes ` select="…"` there as text content, and a [using] whose select=
	// went missing would run FN over the whole document. Refused, by the
	// text it carries, never applied to the root (cx-platform-store#10).
	for it in act.items {
		if it.is_text_node() || it.is_scalar_node() {
			t := if it.is_text_node() {
				it.text_node().value.trim_space()
			} else {
				cx.scalar_value_str_public(it.scalar_value()).trim_space()
			}
			if t != '' {
				return mk_err('cx-err:CXER0104',
					'E_USING_NOT_CALLABLE: modify-doc [using …] carries the text `${t}` beside its lambda — an attribute written after the lambda is text; write select= before it')
			}
		}
	}

	mut sel := ''
	for a in act.attrs {
		if a.name == 'select' {
			sel = cx.scalar_value_str_public(a.value)
		}
	}
	uf := fn [closure, mut env] (el cx.Element) !cx.Node {
		result := invoke_closure(closure, [cx.mk_element(el)], mut env) or {
			return error('E_USING_FAILED: modify-doc [using …] body trapped: ${err.msg()}')
		}
		// §8.10: an FN that traps (yields an [err …] value) FAILED to produce
		// a value — CXER0104, not an err embedded as a document node. A
		// legitimate kind-shift yields a non-err value and passes through.
		if is_err_value(result) {
			return error('E_USING_FAILED: modify-doc [using …] body trapped: ${err_diagnostic(result)}')
		}
		return result
	}
	hash := store_arg_str(args[1]) or { return none }
	// Remote-backed handle: fetch, transform locally, put. The lambda never
	// crosses the wire — client-side execution is the ONLY lambda semantics
	// (a server cannot be asked to run caller code).
	if store_remote_active(ms) {
		text, gerr, gok := store_remote_get(ms.remote, hash)
		if !gok {
			return gerr
		}
		new_hash, new_canonical := store_modify_using_result(text, sel, uf) or {
			return store_using_err(err.msg())
		}
		perr := store_remote_put(ms.remote, new_hash, new_canonical)
		if is_err_value(perr) {
			return perr
		}
		return store_str(new_hash)
	}
	if ms.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
	}
	if !store_doc_present(ms, hash) {
		return mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: ${hash}')
	}
	doc_text := store_doc_text(ms, hash) or {
		return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
	}
	new_hash, new_canonical := store_modify_using_result(doc_text, sel, uf) or {
		return store_using_err(err.msg())
	}
	if store_put_canonical(mut ms, new_hash, new_canonical) or {
		return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
	}
	{
		store_append(mut ms, store_doc_record(new_hash, new_canonical)) or {
			return store_persist_err(ms, err.msg())
		}
	}
	return store_str(new_hash)
}

// store_modify_using_result decodes the doc, applies the using transform over
// the selection, and returns (new content hash, new canonical text). Shared
// by the local and remote (get → transform → put) paths so both produce the
// identical content address for the identical input.
fn store_modify_using_result(doc_text string, sel string, uf StoreUsingFn) !(string, string) {
	doc := store_decode_doc(doc_text)
	if !doc.is_element() {
		return error('doc root is not an element')
	}
	root_el := doc.element()
	result := store_modify_apply_using(root_el, sel.trim_space(), uf)!
	new_canonical := render_canonical(result)
	new_hash := cx.cx_text_hash(new_canonical)!
	return new_hash, new_canonical
}

// store_using_err maps a using-application error to its wire error: an FN
// failure is CXER0104 (per code.md §8.10), anything else (bad select path,
// unparseable doc) keeps the CXER0100 E_OPERAND_KIND shape of the env-free
// modify path.
fn store_using_err(msg string) cx.Node {
	if msg.starts_with('E_USING_FAILED') {
		return mk_err('cx-err:CXER0104', msg)
	}
	return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: ${msg}')
}

// store_apply_action applies one in-place edit (set-attr / remove-attr / append
// / rename) to a single element and returns the modified element. The `remove`
// action is NOT handled here — it deletes a node, which store_modify_rebuild does
// at the parent level. Unknown actions are a hard error.
fn store_apply_action(elem cx.Element, act cx.Element) !cx.Node {
	mut el := elem
	match act.name {
		'set-attr' {
			mut aname := ''
			mut aval := ''
			for a in act.attrs {
				if a.name == 'name' {
					aname = cx.scalar_value_str_public(a.value)
				}
				if a.name == 'value' {
					aval = cx.scalar_value_str_public(a.value)
				}
			}
			mut found := false
			for mut a in el.attrs {
				if a.name == aname {
					a.value = cx.sv_of(aval)
					found = true
				}
			}
			if !found {
				el.attrs << cx.Attribute{
					name:  aname
					value: cx.sv_of(aval)
				}
			}
		}
		'remove-attr' {
			mut aname := ''
			for a in act.attrs {
				if a.name == 'name' {
					aname = cx.scalar_value_str_public(a.value)
				}
			}
			mut kept := []cx.Attribute{}
			for a in el.attrs {
				if a.name != aname {
					kept << a
				}
			}
			el.attrs = kept
		}
		'append' {
			for child in act.items {
				el.items << child
			}
		}
		'rename' {
			mut newname := ''
			for it in act.items {
				if it.is_scalar_node() {
					newname = cx.scalar_value_str_public(it.scalar_node().value)
				}
			}
			if newname != '' {
				el.name = newname
			}
		}
		else {
			return error('unsupported modify action "${act.name}"')
		}
	}

	return cx.mk_element(el)
}

// store_modify_apply (#134-1/#134-2) applies `act` to nodes selected by `sel`
// within `root`, returning the rebuilt root. sel: '' = the root element itself
// (the original root-only behavior; `remove` here is an error — the document root
// cannot be removed); '//name' = every descendant element named `name`; '/name'
// (or bare `name`) = direct children of root named `name`. The path subset
// matches `query`. `[remove select=…]` deletes the matched node(s).
fn store_modify_apply(root cx.Element, sel string, act cx.Element) !cx.Element {
	is_remove := act.name == 'remove'
	if sel == '' {
		if is_remove {
			return error('remove requires a select path (the document root cannot be removed)')
		}
		nr := store_apply_action(root, act)!
		if nr.is_element() {
			return *nr.element()
		}
		return error('modify action did not yield an element')
	}
	target, descendant, preds := store_parse_select(sel)!
	op := StoreModifyOp{
		act:       act
		is_remove: is_remove
	}
	return store_modify_rebuild(root, target, descendant, true, preds, op)
}

// store_parse_select parses an action's `select=` path into (target element
// name, descendant-axis flag, final-step predicates). Extracted from
// store_modify_apply so the `[using FN]` path (#141) shares EXACTLY the same
// select semantics — including the fail-closed predicate handling — with the
// other actions.
//
// #141: a select MAY carry a step predicate (`//t[@mmsi='1']`) to target
// ONE element of a keyed collection. Parse the path via the canonical
// path parser so the final step's element-name and its predicate(s) are
// recovered separately — the old code used the whole remainder as the
// element name, so any `[…]` predicate made the name un-matchable and the
// modify silently became a no-op. The predicate(s) are evaluated per
// candidate by `store_elem_matches_predicates` (the canonical
// PredicateExpr engine), consistent with the cx path engine used in
// `for`-expressions and `query`.
fn store_parse_select(sel string) !(string, bool, []cx.PathPredicate) {
	mut descendant := false
	mut rest := sel
	if rest.starts_with('//') {
		descendant = true
		rest = rest[2..]
	} else if rest.starts_with('/') {
		rest = rest[1..]
	}
	if rest == '' {
		return error('empty select path')
	}
	mut target := rest
	mut preds := []cx.PathPredicate{}
	has_pred_syntax := rest.contains('[')
	if path := cx.parse_path(sel) {
		if path.steps.len > 0 {
			last := path.steps[path.steps.len - 1]
			nt := last.node_test.trim_space()
			if nt.len > 0 && nt != '*' && !nt.contains('(') {
				target = nt
			}
			preds = last.predicates.clone()
		}
	}
	if has_pred_syntax && preds.len == 0 {
		// A predicate was written but could not be parsed/extracted. Fail
		// CLOSED (error) rather than dropping the predicate and matching
		// every element — silently widening a keyed `remove` to the whole
		// collection would be far worse than a clear error.
		return error('unsupported select predicate in "${sel}"')
	}
	// Strip any residual predicate text if the parser did not yield a clean
	// element-name token (keeps the bare-name match correct).
	if i := target.index('[') {
		target = target[..i]
	}
	if target == '' {
		return error('empty select path')
	}
	return target, descendant, preds
}

// StoreUsingFn applies the resolved `[using FN]` closure to one matched
// element, returning its replacement — ANY kind (§8.10 kind-shift).
type StoreUsingFn = fn (cx.Element) !cx.Node

// StoreModifyOp is the walker's operation: either a plain action element
// (set-attr / remove-attr / append / rename, with `remove` handled at the
// parent level), or — when `using_fn` is set — the #141 `[using FN]`
// computed replacement.
struct StoreModifyOp {
	act       cx.Element
	is_remove bool
	using_fn  ?StoreUsingFn
}

// store_modify_apply_using (#141) applies the §8.10 `[using FN]` action: FN
// replaces each node selected by `sel`, with the SAME select semantics as
// every other action (store_parse_select + fail-closed predicates). Empty
// sel = the document root: FN's return becomes the whole new doc. The result
// is a cx.Node, not necessarily an element — kind-shift is allowed.
fn store_modify_apply_using(root cx.Element, sel string, uf StoreUsingFn) !cx.Node {
	if sel == '' {
		return uf(root)!
	}
	target, descendant, preds := store_parse_select(sel)!
	op := StoreModifyOp{
		act:      cx.Element{
			name: 'using'
		}
		using_fn: uf
	}
	return cx.mk_element(store_modify_rebuild(root, target, descendant, true, preds, op)!)
}

// store_elem_matches_predicates evaluates the final-step predicate(s) of a
// `select` path against a single candidate element, reusing the canonical
// `eval_predicate_filter` engine (the same evaluator that powers CXPath
// predicates in `for`-expressions, e.g. `$d//t[@mmsi='1']`). Returns true
// iff EVERY predicate holds. An empty predicate list matches unconditionally
// (the bare-name path already gated entry). A predicate whose shape the
// engine does not support fails CLOSED (returns false) so a keyed select can
// never accidentally widen to every element — critical for the destructive
// `remove` action (#141).
fn store_elem_matches_predicates(el cx.Element, preds []cx.PathPredicate) bool {
	if preds.len == 0 {
		return true
	}
	mut attrs := map[string]string{}
	for a in el.attrs {
		attrs[a.name] = cx.scalar_value_str_public(a.value)
	}
	mut child_count := 0
	for it in el.items {
		if it.is_element() {
			child_count++
		}
	}
	item := Item{
		kind:           'element'
		name:           el.name
		attrs:          attrs
		children_count: child_count
	}
	ctx := PredicateEvalContext{
		bindings: map[string]Value{}
	}
	for pred in preds {
		expr := pred.expr or {
			// No parsed expr available — cannot evaluate; fail closed.
			return false
		}

		filtered := eval_predicate_filter([item], expr, ctx) or {
			// Unsupported predicate shape — fail closed (do NOT match).
			return false
		}
		if filtered.len == 0 {
			return false
		}
	}
	return true
}

// store_modify_rebuild walks an element, applying the op to (or, for `remove`,
// deleting) child elements named `target`. `match_here` gates whether matches
// apply at the current level: true everywhere for the descendant axis, true only
// at the root level for the child axis (deeper structure is preserved verbatim).
fn store_modify_rebuild(el cx.Element, target string, descendant bool, match_here bool, preds []cx.PathPredicate, op StoreModifyOp) !cx.Element {
	mut new_items := []cx.Node{}
	for item in el.items {
		if item.is_element() {
			child := item.element()
			// #141: a name match is necessary but not sufficient — the
			// step predicate(s) must also hold, so `//t[@mmsi='1']` hits
			// exactly the keyed element, not every `t`.
			if match_here && child.name == target && store_elem_matches_predicates(child, preds) {
				if uf := op.using_fn {
					// #141 [using FN]: the replacement is a NEW computed
					// value — the walker does not descend into it looking
					// for further matches (the outermost match wins), unlike
					// set-attr &co whose result preserves the original
					// structure.
					new_items << uf(child)!
					continue
				}
				if op.is_remove {
					continue // delete the matched node
				}
				nr := store_apply_action(child, op.act)!
				if descendant && nr.is_element() {
					new_items << cx.mk_element(store_modify_rebuild(nr.element(), target, descendant,
						true, preds, op)!)
				} else {
					new_items << nr
				}
			} else if descendant {
				new_items << cx.mk_element(store_modify_rebuild(child, target, descendant, true, preds, op)!)
			} else {
				new_items << item // child axis: deeper structure unchanged
			}
		} else {
			new_items << item
		}
	}
	return cx.Element{
		...el
		items: new_items
	}
}

// StoreQueryMatch is one (doc-hash, match) pair of the row-path scan — the
// shared substrate under [$store:query] (which wraps each pair in the L97
// provenance tuple) and [$store:source] (which returns the payloads).
struct StoreQueryMatch {
	hash string
	node cx.Node
}

// store_source_ref spells the L97 source-reference string carried on every
// query tuple's `source=` attribute: the store's canonical URL + `#` + the
// CXPath as given (store.md §6.2).
fn store_source_ref(ms &MemStore, cxpath string) string {
	return '${ms.url}#${cxpath}'
}

// store_query_tuple builds one row of the L97 flat provenance-bearing
// relation: [result doc=HASH source=REF MATCH] (store.md §6.2/§12).
fn store_query_tuple(doc_hash string, source_ref string, m cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'result'
		attrs: [
			cx.Attribute{
				name:  'doc'
				value: cx.sv_of(doc_hash)
			},
			cx.Attribute{
				name:  'source'
				value: cx.sv_of(source_ref)
			},
		]
		items: [m]
	})
}

// store_wire_result_text renders one L97 tuple for a service wire (the
// store wire's `query` event, the profile's [query-result …] body the gRPC
// edge re-frames). An element payload rides verbatim — the frame IS the
// executor's tuple. A scalar or text payload (an attribute value, a
// `text()` node) cannot ride CX text typed — a string scalar and a text node
// spell alike — so it rides its ast_bin, as the comp= lane's rows do:
// [result doc= source= typed=1 [body::bytes 0x…]], decoded by
// store_wire_result_node (store.md §12, cx-platform-store#38: remote ≡ local).
fn store_wire_result_text(r cx.Node) string {
	if r.is_element() && r.element().name == 'result' && r.element().items.len == 1
		&& !r.element().items[0].is_element() {
		rv := r.element()
		env := cx.parse(store_planar_wrap_rows([rv.items[0]])[0]) or { return render_canonical(r) }
		if env.elements.len == 1 && env.elements[0].is_element() {
			mut attrs := rv.attrs.clone()
			attrs << cx.Attribute{
				name:  'typed'
				value: cx.sv_of('1')
			}
			return render_canonical(cx.mk_element(cx.Element{
				name:  'result'
				attrs: attrs
				items: env.elements[0].element().items
			}))
		}
	}
	return render_canonical(r)
}

// store_wire_result_node decodes one wire tuple back into the executor's: a
// typed=1 frame's payload from its ast_bin; any other frame as it came.
fn store_wire_result_node(ev cx.Element) cx.Node {
	if sw_attr(ev, 'typed') == '1' {
		row := store_planar_unwrap_item(ev) or { return cx.mk_element(ev) }
		return store_query_tuple(sw_attr(ev, 'doc'), sw_attr(ev, 'source'), row)
	}
	return cx.mk_element(ev)
}

// store_query_plan parses a query CXPath into its name-path steps and the
// FINAL step's predicates, refusing (error) anything outside the shipped §12
// subset: plain-name child/descendant steps, predicates on the final step
// only, a leading `//`. Fail-closed — an unsupported axis, wildcard, function
// step, or intermediate predicate is an error, never a silently-wrong walk
// (the pre-fix engine matched the LAST segment's name only, answering
// `/meta/src` with root-level `src` elements — the exact silent-wrong-answer
// class this closes).
fn store_query_plan(elem_path string) !(cx.PathNode, []cx.PathPredicate) {
	path := cx.parse_path(elem_path)!
	if path.form !in [cx.PathForm.absolute, cx.PathForm.relative, cx.PathForm.descendant] {
		return error('path form `${path.form}` is not a name path')
	}
	if path.steps.len == 0 {
		return error('empty path')
	}
	for i, st in path.steps {
		if st.axis !in [cx.PathAxis.child, cx.PathAxis.descendant, cx.PathAxis.descendant_or_self] {
			return error('unsupported axis `${st.axis}` at step ${i + 1}')
		}
		nt := st.node_test.trim_space()
		if nt == '' || nt == '*' || nt.contains('(') {
			return error('unsupported node test `${st.node_test}` at step ${i + 1}')
		}
		if st.predicates.len > 0 && i != path.steps.len - 1 {
			return error('predicates are supported on the final step only')
		}
	}
	return path, path.steps[path.steps.len - 1].predicates
}

// StorePathQuery is a store CXPath compiled once per query (store.md §12,
// cx-platform-store#38): the in-memory evaluator's own path expression,
// evaluated over each document bound as $doc — so a store query answers what
// `cx select PATH` answers over each document (child-path predicates,
// positions counted within the document, the evaluator's type-strict
// comparisons), never a store-side subset that drops what it cannot read.
struct StorePathQuery {
	body      cx.ProgramNode
	attr_tail bool // a trailing attribute step: a row is the attribute's value (§6.2)
	// cx-platform-store#93: NAME when the path is exactly `//NAME` (one descendant step,
	// a bare name test, no predicate) — store_path_rows walks the document for it
	desc_name string
}

// store_path_compile parses a query CXPath. A bare relative step is the
// absolute child step (§12). Anything the evaluator does not take as a path
// expression — a call, a union, a literal, a `$doc/…` binding read — is an
// error the caller refuses CXER5012 before any row.
fn store_path_compile(path_text string) !StorePathQuery {
	src := path_text.trim_space()
	if src == '' {
		return error('empty path')
	}
	mut prog := cx.parse_program(src) or { return error('parse: ${err.msg()}') }
	if prog.body is cx.ProgramPathExpr {
		if prog.body.leading == .relative {
			prog = cx.parse_program('/' + src) or { return error('parse: ${err.msg()}') }
		}
	}
	body := prog.body
	if body is cx.ProgramPathExpr {
		if body.leading == .relative || body.steps.len == 0 {
			return error('not a rooted path')
		}
		return StorePathQuery{
			body:      body
			attr_tail: body.steps[body.steps.len - 1].axis == .attribute
			desc_name: store_desc_name_of(body)
		}
	}
	return error('not a path expression (a call, a union, a literal or a binding read)')
}

// store_path_rows answers one document's rows: the evaluator's matches over
// `doc`, in document order, a trailing attribute step's [name value] field
// unwrapped to its value (§6.2). An evaluation error is returned as the err
// node — the caller's whole answer, never a partial relation. `env` is the
// scan's one sandboxed environment, re-bound per document.
fn store_path_rows(doc cx.Node, q &StorePathQuery, mut env MatchEnv) ([]cx.Node, ?cx.Node) {
	if q.desc_name != '' {
		if rows := store_desc_name_rows(doc, q.desc_name) {
			return rows, none
		}
	}
	env.bind_set('doc', doc)
	env.bind_set('input', doc)
	r := code.eval(q.body, mut env) or { return []cx.Node{}, code.err_to_node(err) }
	if is_err_value(r) {
		return []cx.Node{}, r
	}
	mut rows := []cx.Node{}
	if r.is_element() && r.element().name == '' {
		items := r.element().items
		rows = []cx.Node{cap: items.len}
		for it in items {
			if q.attr_tail && it.is_element() && it.element().items.len == 1 {
				rows << it.element().items[0]
			} else {
				rows << it
			}
		}
	} else {
		rows << r
	}
	return rows, none
}

// store_desc_name_of answers NAME when the path is exactly `//NAME`: one descendant step
// with a bare name test (no `*`, no prefix, no kind or namespace test, no explicit axis)
// and no predicate — the shape the name index's leaf projection answers (§6.5a).
fn store_desc_name_of(pe cx.ProgramPathExpr) string {
	if pe.leading != .descendant || pe.steps.len != 1 {
		return ''
	}
	st := pe.steps[0]
	if st.axis != .descendant_or_self || st.axis_explicit || st.kind_test != .none
		|| st.ns_kind != .none || st.predicates.len > 0 || st.name == '' || st.name == '*'
		|| st.name.contains(':') {
		return ''
	}
	return st.name
}

// store_desc_name_rows answers `//NAME` over one document without the evaluator
// (cx-platform-store#93: the evaluator's per-document setup was ~3/4 of a cached scan):
// the elements named NAME in document order, the root first when it is one — the rows the
// evaluator answers, as the leaf projection's (§6.5a). A document holding the labeled
// slot `:NAME`, an item that is neither an element, a text nor a scalar, or one that is
// not an element, is declined (none): the evaluator answers it.
fn store_desc_name_rows(doc cx.Node, name string) ?[]cx.Node {
	if !doc.is_element() {
		return none
	}
	mut rows := []cx.Node{}
	if !store_desc_name_walk(doc, name, name_index_slot_prefix + name, mut rows) {
		return none
	}
	return rows
}

fn store_desc_name_walk(n cx.Node, name string, slot string, mut rows []cx.Node) bool {
	e := n.element()
	if e.name == slot {
		return false
	}
	if e.name == name {
		rows << n
	}
	for it in e.items {
		if it.is_element() {
			if !store_desc_name_walk(it, name, slot, mut rows) {
				return false
			}
		} else if !it.is_text_node() && !it.is_scalar_node() {
			// any other item (a slot, a sequence, a marker …) may hold elements the
			// evaluator reads: the evaluator answers the document
			return false
		}
	}
	return true
}

// store_query_walk evaluates the planned name-path steps over one decoded
// doc, STEPWISE, anchored at the DOCUMENT node (#768, ruled 2026-08-10 —
// XPath-correct): `/a` selects the ROOT element when named a (so a
// per-entity doc whose root IS the entity is addressable); `//a` is
// descendant-or-self (the root INCLUDED) plus every descendant named a;
// `/a/b` = b children of a root named a; `//a/b` = b children of a elements
// at any depth; `//a//b` = b descendants of those a's. Returns the final
// step's candidates in document order (the root precedes its descendants).
fn store_query_walk(doc cx.Node, path cx.PathNode) []cx.Node {
	first := path.steps[0]
	mut cur := []cx.Node{}
	first_desc := path.form == cx.PathForm.descendant
		|| first.axis in [cx.PathAxis.descendant, cx.PathAxis.descendant_or_self]
	if doc.is_element() && doc.element().name == first.node_test {
		// The document node's child axis reaches the root element itself.
		cur << doc
	}
	if first_desc {
		store_collect_by_name(doc, first.node_test, true, mut cur)
	}
	for si in 1 .. path.steps.len {
		st := path.steps[si]
		desc := st.axis in [cx.PathAxis.descendant, cx.PathAxis.descendant_or_self]
		mut next := []cx.Node{}
		for c in cur {
			store_collect_by_name(c, st.node_test, desc, mut next)
		}
		cur = next.clone()
	}
	return cur
}

// store_query_scan is the row-path CXPath scan: (doc-hash, match) pairs in
// (doc insertion order × document order). §3.5/§12 SUBSET: multi-segment
// plain-name paths (child + descendant axes), FINAL-step predicates, and a
// trailing attribute axis. The full CXPath grammar + parallel scan are
// deferred to the integration suite. A failure returns the err VALUE via the
// (matches, errn, ok) triple — never a silent empty.
fn store_query_scan(ms &MemStore, path_text string) ([]StoreQueryMatch, cx.Node, bool) {
	mut none_derived := map[string]string{}
	return store_query_scan_vis(ms, path_text, unsafe { nil }, mut none_derived)
}

// store_query_scan_vis is the scan over the class-`cls` corpus when `cls` is
// set (store.md §6.7, #801): each doc is walked as its projection, so counts
// and aggregates over the answer are visibility-consistent by construction,
// and each tuple names the doc by its class-corpus address (a true hash below
// the class would leak existence); `derived` collects those addresses.
fn store_query_scan_vis(ms &MemStore, path_text string, cls &VisClass, mut derived map[string]string) ([]StoreQueryMatch, cx.Node, bool) {
	return store_query_scan_sink(ms, path_text, cls, mut derived, unsafe { nil })
}

// StoreQuerySink takes a scan's matches while it runs (cx-platform-store#55): every `every`
// documents the scan visits, the matches found since the last call go to `take` (and leave the
// scan's own answer, which then holds only the matches after the last call). `take` answers
// false to stop the scan (its reader is gone). The store wire streams a query's results this
// way, so a scan over a large store sends its first frames at once, not after the whole store.
struct StoreQuerySink {
	every int = 512
	take  fn (voidptr, []StoreQueryMatch) bool = unsafe { nil }
	ctx   voidptr
}

// store_query_scan_sink is store_query_scan_vis with a sink (nil: none): the relation is the
// same, row for row and in order, split between the sink's calls and the answer's tail
fn store_query_scan_sink(ms &MemStore, path_text string, cls &VisClass, mut derived map[string]string, sink &StoreQuerySink) ([]StoreQueryMatch, cx.Node, bool) {
	// #192: a trailing attribute step (`/@name`) and element predicates
	// (`[= $_@k 'v']`) reuse the same predicate engine as modify-doc's
	// `select=`, so `query` and `modify` are symmetric. A path the plan cannot
	// evaluate exactly fails CLOSED with CXER5012 (never a silent empty result
	// masquerading as "no matches" — the exact bug this closes).
	// §12 (cx-platform-store#38): the path is the in-memory evaluator's, run
	// over each document — what it does not take as a path refuses CXER5012
	// before any row (never a silent empty result masquerading as "no
	// matches").
	q := store_path_compile(path_text) or {
		return []StoreQueryMatch{}, mk_err('cx-err:CXER5012',
			'E_XSP_STORE_UNSUPPORTED: query CXPath `${path_text}` is not a path the evaluator answers (${err.msg()}) — refusing to return a lying empty result'), false
	}
	mut out := []StoreQueryMatch{}
	// §6.5: a declared range index answering a final-step range conjunct
	// prunes the documents visited — a superset of the matching ones, visited
	// in doc_order through the unchanged evaluation below, so the relation is
	// the full scan's, row for row. Only a plain name path with final-step
	// predicates is planned; any other path is the scan.
	positions, seek := store_range_plan_text(ms, path_text) or {
		return []StoreQueryMatch{}, store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: range index: ${err.msg()}'), false
	}
	// §6.8: a declared spatial index answering a final-step geo conjunct
	// prunes the same way; with a range seek too, the visit is their
	// intersection (both conjuncts must hold).
	// the evaluation reads geo (§6.8): the sandbox with the pure geo module,
	// taken from the pool when the path names geo (a path that calls no geo
	// function pays nothing) and given back when the scan answered
	geo := path_text.contains('geo:')
	mut env := if geo { store_geo_env_take() } else { code.new_sandbox_env() }
	// §6.8: a visibility class walks projections, so it reads no row from the index
	sp_positions, sp_seek, _, sp_entries, sp_rows := store_spatial_plan(ms, path_text, &q, mut env, cls == unsafe { nil }) or {
		return []StoreQueryMatch{}, store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: spatial index: ${err.msg()}'), false
	}
	mut visit := []string{}
	// §6.5a (cx-platform-store#43): the element-name index prunes to the
	// documents holding every name the path's leading steps need — again a
	// superset of the matching ones
	npos, nnames, pruned := store_name_plan(ms, &q) or {
		return []StoreQueryMatch{}, store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: name index: ${err.msg()}'), false
	}
	// every index that answers the path narrows the positions visited; with
	// several, the visit is their intersection (each is a superset of the
	// matching documents), in doc_order
	mut cand := []int{}
	mut narrowed := false
	if seek {
		cand = unsafe { positions } // read only: narrowed below into new arrays
		narrowed = true
	}
	if sp_seek {
		if narrowed {
			mut in_sp := map[int]bool{}
			for p in sp_positions {
				in_sp[p] = true
			}
			cand = cand.filter(it in in_sp)
		} else {
			cand = unsafe { sp_positions }
		}
		narrowed = true
	}
	// §6.5a: `//NAME` over the leaf projection — each document's rows are its
	// leaf elements of NAME as the index holds them, in doc_order × document
	// order; a document holding a NAME that is not a leaf is decoded and
	// evaluated as below. No other index narrows such a path, and a visibility
	// class walks projections of its own, so neither applies here.
	if pruned && !seek && !sp_seek && cls == unsafe { nil } {
		if _, pj := store_name_projection(ms, &q) {
			keys := store_root_keys_at(ms, npos)
			mut loaded := 0
			mut projected := 0
			for i, k in keys {
				s0 := pj.start[i]
				s1 := pj.start[i + 1]
				if pj.seq[s0..s1].any(it < 0) {
					loaded++
					doc := store_doc_node_read(ms, k) or {
						// cx-platform-store#120 / #125: store_integrity_err asks the failed fetch.
						return []StoreQueryMatch{}, store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}'), false
					}
					rows, rerr := store_path_rows(doc, &q, mut env)
					if e := rerr {
						return []StoreQueryMatch{}, e, false
					}
					for r in rows {
						out << StoreQueryMatch{
							hash: k
							node: r
						}
					}
					continue
				}
				for si in s0 .. s1 {
					out << StoreQueryMatch{
						hash: k
						node: pj.vals[pj.seq[si]]
					}
				}
				projected += s1 - s0
			}
			mut nix := unsafe { ms.name_ix }
			nix.last_pruned = true
			nix.last_names = nnames
			nix.last_candidates = keys.len
			nix.last_decoded = loaded
			nix.last_projected = projected
			if geo {
				store_geo_env_give(mut env)
			}
			return out, store_null(), true
		}
	}
	if ms.name_ix != unsafe { nil } {
		mut nix0 := unsafe { ms.name_ix }
		nix0.last_projected = 0
	}
	if pruned {
		// §6.5a, the value prune: a first predicate [= $_/NAME/@ATTR 'TEXT']
		// read from NAME's leaves drops the documents none of whose NAMEs may
		// pass it (a visibility class walks projections of its own: not here)
		mut vpos := unsafe { npos }
		if cls == unsafe { nil } {
			if vn, va, vt := store_name_value_test(&q) {
				vpos = store_name_value_prune(ms, npos, vn, va, vt)
			}
		}
		cand = if narrowed { name_index_intersect_set(vpos, cand) } else { unsafe { vpos } }
		narrowed = true
	}
	// a narrowed scan reads only the keys it visits (#43); the full scan
	// reads the live order itself (no copy without a cold tier)
	if narrowed {
		visit = store_root_keys_at(ms, cand)
	} else {
		visit = store_root_keys(ms)
	}
	if ms.range_ix != unsafe { nil } {
		mut set := unsafe { ms.range_ix }
		set.last_seek = seek
		set.last_candidates = visit.len
	}
	if ms.spatial_ix != unsafe { nil } {
		mut sset := unsafe { ms.spatial_ix }
		sset.last_seek = sp_seek
		sset.last_candidates = visit.len
		sset.last_entries = sp_entries
	}
	if ms.name_ix != unsafe { nil } {
		mut nix := unsafe { ms.name_ix }
		nix.last_pruned = pruned
		nix.last_names = nnames
		nix.last_candidates = visit.len
		nix.last_decoded = visit.len
	}
	// §6.8: a candidate whose row the seek read off a plain point is answered
	// with it, undecoded (its position is cand[vi]: a spatial seek narrowed)
	mut served := 0
	for vi, h0 in visit {
		if sink != unsafe { nil } && vi > 0 && vi % sink.every == 0 && out.len > 0 {
			if !sink.take(sink.ctx, out) {
				if geo {
					store_geo_env_give(mut env)
				}
				return []StoreQueryMatch{}, store_null(), true
			}
			out = []StoreQueryMatch{}
		}
		if sp_rows.len > 0 {
			if pn := sp_rows[cand[vi]] {
				out << StoreQueryMatch{
					hash: h0
					node: pn
				}
				served++
				continue
			}
		}
		if store_root_is_blob(ms, h0) {
			// F1': opaque documents carry no queryable structure — the
			// structured query walks structured docs only.
			continue
		}
		mut doc := store_doc_node_read(ms, h0) or {
			// cx-platform-store#120 / #125: store_integrity_err asks the failed fetch.
			return []StoreQueryMatch{}, store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}'), false
		}
		mut h := h0
		if cls != unsafe { nil } {
			p, _, changed := vis_project_store(ms, cls, doc)
			if changed {
				doc = p
				ph := cx.cx_node_hash(p) or {
					return []StoreQueryMatch{}, store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}'), false
				}
				derived[ph] = h0 + '@' + cls.name
				h = ph
			}
		}
		rows, rerr := store_path_rows(doc, &q, mut env)
		if e := rerr {
			return []StoreQueryMatch{}, e, false
		}
		for r in rows {
			out << StoreQueryMatch{
				hash: h
				node: r
			}
		}
	}
	if served > 0 {
		mut sset := unsafe { ms.spatial_ix }
		sset.last_served = served
		if ms.name_ix != unsafe { nil } {
			mut nix := unsafe { ms.name_ix }
			nix.last_decoded = visit.len - served
		}
	} else if ms.spatial_ix != unsafe { nil } {
		mut sset := unsafe { ms.spatial_ix }
		sset.last_served = 0
	}
	if geo {
		store_geo_env_give(mut env)
	}
	return out, store_null(), true
}

// store_source implements [$store:source]: the L97 source-form scan — the
// SAME CXPath evaluation as [$store:query], returning the matched VALUES
// (the query tuples' payloads, same order, no provenance wrapper). This is
// THE store-side generator source form for planar comprehensions (code.md
// §7.8): `[?for [in $o [$store:source $s "//order"]] …]` binds `$o` to each
// match, and the comprehension's source set stays nameable from the text.
fn store_source(args []cx.Node) ?cx.Node {
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	// cx-platform-store#14/#26: the pushdown reads the columnar parts, so the
	// records since the last commit land first (a read-only handle cannot: its
	// pushdown declines and the row scan answers).
	if store_columnar_pending(ms) && !ms.read_only {
		$if cxstore_columnar ? {
			store_columnar_flush(mut ms) or { return store_persist_err(ms, err.msg()) }
		}
	}
	path_text := (store_arg_str(args[1]) or { return none }).trim_space()
	// store.md §6.7 (#801): `{class: c}` — the class-c corpus's values, the
	// same scan as query's class form (aggregates over them are
	// visibility-consistent by construction).
	vcls := if args.len > 2 { vis_opt_class(args[2]) } else { '' }
	if vcls != '' {
		vclass := vis_class_arg(ms, vcls) or { return mk_err(vis_err_class, err.msg()) }
		if store_remote_active(ms) || ms.backend == 'columnar' {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: a class-scoped source runs over a local object-graph store (store.md §6.7)')
		}
		mut derived := map[string]string{}
		vpairs, vqerr, vqok := store_query_scan_vis(ms, path_text, &vclass, mut derived)
		if !vqok {
			return vqerr
		}
		mut vvals := []cx.Node{cap: vpairs.len}
		for p in vpairs {
			vvals << p.node
		}
		return store_seq(vvals)
	}
	if store_remote_active(ms) {
		// The wire carries the L97 tuples; the source form is their payloads.
		r := store_remote_query(ms.remote, path_text)
		if is_err_value(r) {
			return r
		}
		mut vals := []cx.Node{}
		if r.is_element() {
			for it in r.element().items {
				if it.is_element() && it.element().name == 'result' && it.element().items.len == 1 {
					vals << it.element().items[0]
				}
			}
		}
		return store_seq(vals)
	}
	if ms.backend == 'columnar' {
		// The same pushdown envelope as query — identical values from either
		// executor (the L97 parity contract).
		$if cxstore_columnar ? {
			if pairs := store_columnar_query_matches(ms, path_text) {
				mut vals := []cx.Node{cap: pairs.len}
				for p in pairs {
					vals << p.node
				}
				return store_seq(vals)
			}
		}
	}
	pairs, qerr, qok := store_query_scan(ms, path_text)
	if !qok {
		return qerr
	}
	mut vals := []cx.Node{cap: pairs.len}
	for p in pairs {
		vals << p.node
	}
	return store_seq(vals)
}

// store_query_rebase_source rewrites each tuple's `source=` to the CALLER's
// source reference. A remote answer arrives with the SERVER's own store URL
// (its honest local provenance), but the caller's coordinates for that source
// are its handle URL — the rebase keeps provenance caller-coherent and keeps
// the server's local URL spelling out of caller-visible tuples (beyond what
// `capabilities` already reports). Non-tuple nodes (err values) pass through.
fn store_query_rebase_source(r cx.Node, src string) cx.Node {
	if r.is_element() {
		rv := *r.element()
		if rv.name == 'err' {
			return r
		}
		mut items := []cx.Node{cap: rv.items.len}
		for it in rv.items {
			if it.is_element() && it.element().name == 'result' {
				itv := *it.element()
				mut attrs := []cx.Attribute{cap: itv.attrs.len}
				for a in itv.attrs {
					if a.name == 'source' {
						attrs << cx.Attribute{
							name:  'source'
							value: cx.sv_of(src)
						}
					} else {
						attrs << a
					}
				}
				items << cx.mk_element(cx.Element{
					...itv
					attrs: attrs
				})
			} else {
				items << it
			}
		}
		return cx.mk_element(cx.Element{
			...rv
			items: items
		})
	}
	return r
}

// store_query implements [$store:query]: the L97 FLAT provenance-bearing
// relation — one [result doc= source= MATCH] tuple per match (store.md
// §6.2/§12; the former doc-keyed [result hash= [seq …]] nesting is retired).
// Both execution paths (this row scan and the columnar column projection)
// emit the identical relation — the #711 shape-parity contract.
fn store_query(args []cx.Node) ?cx.Node {
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	// cx-platform-store#14/#26: the pushdown reads the columnar parts, so the
	// records since the last commit land first (a read-only handle cannot: its
	// pushdown declines and the row scan answers).
	if store_columnar_pending(ms) && !ms.read_only {
		$if cxstore_columnar ? {
			store_columnar_flush(mut ms) or { return store_persist_err(ms, err.msg()) }
		}
	}
	// The CXPath argument is a plain string scalar; take its raw value, NOT
	// render_canonical (which would quote it to `'//user'` and defeat the
	// `//` / `/` prefix check).
	path_text := (store_arg_str(args[1]) or { return none }).trim_space()
	// store.md §6.7 (#801): `{class: c}` answers over the class-c corpus —
	// the local scan only (a remote or columnar pushdown serves no class view
	// in slice 1, so it refuses rather than answering the true corpus).
	vcls := if args.len > 2 { vis_opt_class(args[2]) } else { '' }
	if vcls != '' && store_remote_active(ms) && ms.remote.scheme in ['cx-store', 'cx-store+xsp'] {
		// slice 2 (#1939): the store wire serves class views — the class goes
		// to the server, which answers it or refuses (CXER1148 / CXER1149)
		r := xsp_client_query_class(ms.remote, path_text, vcls)
		return store_query_rebase_source(r, store_source_ref(ms, path_text))
	}
	if vcls != '' {
		vclass := vis_class_arg(ms, vcls) or { return mk_err(vis_err_class, err.msg()) }
		if store_remote_active(ms) || ms.backend == 'columnar' {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: a class-scoped query runs over a local object-graph store (store.md §6.7)')
		}
		vsrc := store_source_ref(ms, path_text)
		mut derived := map[string]string{}
		vpairs, vqerr, vqok := store_query_scan_vis(ms, path_text, &vclass, mut derived)
		if !vqok {
			return vqerr
		}
		for k, v in derived {
			ms.vis_derived[k] = v
		}
		mut vresults := []cx.Node{}
		for p in vpairs {
			vresults << store_query_tuple(p.hash, vsrc, p.node)
		}
		return store_seq(vresults)
	}
	// Remote backend: push the query to the server instead of scanning the
	// local doc map — which is EMPTY for a remote-backed handle, so the old code
	// silently returned `()` even when the server had matches (#119). A backend
	// without query pushdown raises CXER5012 rather than lying with an empty seq.
	if store_remote_active(ms) {
		r := store_remote_query(ms.remote, path_text)
		return store_query_rebase_source(r, store_source_ref(ms, path_text))
	}
	src := store_source_ref(ms, path_text)
	if ms.backend == 'columnar' {
		// #129 D5 §6: a column-projecting query is lowered to a columnar scan that
		// reads only the projected column (not every doc). A path that does not
		// reduce to a single promoted column returns none here and falls through to
		// row materialization below (which reads __cx_doc) — correct, just not
		// accelerated. No silent full-scan masquerading as pushdown.
		$if cxstore_columnar ? {
			if pairs := store_columnar_query_matches(ms, path_text) {
				mut results := []cx.Node{}
				for p in pairs {
					results << store_query_tuple(p.hash, src, p.node)
				}
				return store_seq(results)
			}
		}
	}
	pairs, qerr, qok := store_query_scan(ms, path_text)
	if !qok {
		return qerr
	}
	mut results := []cx.Node{}
	for p in pairs {
		results << store_query_tuple(p.hash, src, p.node)
	}
	return store_seq(results)
}

// store_query_split_attr splits a CXPath ending in a `/@attr` attribute step into
// (attr-name, element-path). Returns ('', path) when there is no trailing
// attribute step. Only a FINAL attribute step is an axis (`//user/@email`);
// `@k=` inside `[…]` is a predicate handled by store_parse_select.
fn store_query_split_attr(path string) (string, string) {
	idx := path.last_index('/@') or { return '', path }
	// the `@` must be after the last `]` (else it is inside a predicate).
	last_pred := path.last_index(']') or { -1 }
	if idx < last_pred {
		return '', path
	}
	attr := path[idx + 2..]
	// a bare attr name only (no further steps / brackets)
	if attr == '' || attr.contains('/') || attr.contains('[') {
		return '', path
	}
	return attr, path[..idx]
}

// store_elem_attr_node returns an element's attribute value as a scalar node, or
// none when the attribute is absent (the attribute-axis match).
fn store_elem_attr_node(el cx.Element, name string) ?cx.Node {
	for a in el.attrs {
		if a.name == name {
			return cx.mk_scalar(.string_type, a.value)
		}
	}
	return none
}

// store_collect_by_name walks `node` collecting elements named `target`.
// When `descendant` is true it recurses into every descendant; otherwise
// it inspects only the direct children of the root element.
fn store_collect_by_name(node cx.Node, target string, descendant bool, mut out []cx.Node) {
	if node.is_element() {
		for child in node.element().items {
			if child.is_element() {
				if child.element().name == target {
					out << child
				}
			}
			if descendant {
				store_collect_by_name(child, target, descendant, mut out)
			}
		}
	}
}

// store_migrate implements §3.10: copy every doc + alias from `from` to
// `to`, re-validating integrity on fetch. Doc IDs are content hashes, so
// IDs are preserved. Returns the migration-report element.
fn store_migrate(args []cx.Node) ?cx.Node {
	from, ferr, fok := store_get_open(args[0])
	if !fok {
		return ferr
	}
	mut to, terr, tok := store_get_open(args[1])
	if !tok {
		return terr
	}
	if to.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${to.url}')
	}
	// Stream 20: erasure attribution rides the copy — but columnar persists
	// no E records, so tombstone attribution would silently vanish there on
	// the first flush (the columnar carriage gap, recorded); refuse instead.
	if to.backend == 'columnar' && from.erased.len > 0 {
		return mk_err('cx-err:CXER1144',
			'E_STORE_SUBJECT_UNSUPPORTED: migrate destination ${to.url} is columnar — it persists no erasure tombstones, so ${from.erased.len} lawful-erasure attribution record(s) would be dropped (erasure_compliance §6/§7)')
	}
	mut doc_count := 0
	mut verified := 0
	mut bytes_written := 0
	for h in store_root_keys(from) {
		if store_root_is_blob(from, h) {
			// F1' opaque blob: read through the VERIFYING blob path (raw-hash
			// checked at the read boundary), copy through the blob channel so
			// the destination keeps the kind — never the canonical doc path.
			raw := store_get_blob_local(from, h) or {
				return store_integrity_err(from, 'E_STORE_INTEGRITY_MISMATCH: ${h}: ${err.msg()}')
			}
			key := store_put_blob_local(mut to, raw) or {
				return store_integrity_err(to, 'E_STORE_INTEGRITY_MISMATCH: ${h}: ${err.msg()}')
			}
			if key != h {
				return store_integrity_err(to,
					'E_STORE_INTEGRITY_MISMATCH: blob ${h} re-keyed to ${key} on migrate')
			}
			bytes_written += raw.len
			verified++
			doc_count++
			continue
		}
		// Route through the doc abstraction on BOTH sides so migration copies the
		// real docs regardless of each store's model (object-graph stores keep docs
		// in the graph, not the flat `docs` map). A reconstruct failure on the source
		// is a hard integrity error — never a silent skip / zero-doc migration.
		text := store_doc_text(from, h) or {
			return store_integrity_err(from, 'E_STORE_INTEGRITY_MISMATCH: ${h}: ${err.msg()}')
		}
		rehash := cx.cx_text_hash(text) or {
			return store_integrity_err(from, 'E_STORE_INTEGRITY_MISMATCH: ${h}')
		}
		if rehash != h {
			return store_integrity_err(from,
				'E_STORE_INTEGRITY_MISMATCH: stored ${h} rehashes to ${rehash}')
		}
		verified++
		// Stream 20: a subject-bearing doc routes through the subject arm on
		// the destination (whole-doc sealed object under the destination's
		// OWN SEK; custody refusals CXER1144 apply there) — the plain path
		// would silently re-key it under the tenant KEK and defeat
		// crypto-shredding at the copy.
		mut routed := false
		if text.contains('subject=') {
			if pd := cx.parse(text) {
				if pd.elements.len > 0 {
					if subj := store_subject_attr(pd.elements[0]) {
						r := store_put_doc_subject(mut to, pd.elements[0], subj, text,
							h)
						if is_err_value(r) {
							return r
						}
						routed = true
						bytes_written += text.len
					}
				}
			}
		}
		if !routed {
			if store_put_canonical(mut to, h, text) or {
				return store_integrity_err(to, 'E_STORE_INTEGRITY_MISMATCH: ${h}: ${err.msg()}')
			}
			{
				bytes_written += text.len
			}
		}
		doc_count++
	}
	for a in store_alias_names(from) {
		store_alias_set_local(mut to, a, store_alias(from, a) or { continue })
	}
	store_erased_carry(from, mut to) or {
		return store_integrity_err(from, 'E_STORE_INTEGRITY_MISMATCH: migrate: erased-map carriage: ${err.msg()}')
	}
	store_persist(mut to) or { return store_persist_err(to, err.msg()) }
	to.log_records = store_root_count(to) + store_alias_count(to)
	return cx.mk_element(cx.Element{
		name:  'migration-report'
		attrs: [
			cx.Attribute{
				name:  'doc-count'
				value: cx.sv_of(i64(doc_count))
			},
			cx.Attribute{
				name:  'hashes-verified'
				value: cx.sv_of(i64(verified))
			},
			cx.Attribute{
				name:  'bytes-written'
				value: cx.sv_of(i64(bytes_written))
			},
		]
	})
}

// ── bundled module source ────────────────────────────────────────────
//
// The canonical cx-platform/store surface (stdlib/store.cx) is embedded as
// stdlib_src_store in Ring-1 stdlib_bundle.v with the other bundle
// sources (relocated at I3 seam H — a Ring-1 file must not reference a
// const defined in this Ring-2 pack). Bodies forward to the native
// primitives above.

// store_put_text_lane — put-doc-text's lane (cx-platform-store#25): the
// strict-canonical bytes and the address of a parsed text that is ONE
// element, with no prolog and no doctype, that no strict-canonical pass
// rewrites — cx_node_hash_doc over the element, which leaves it as it stands,
// so the parse is the tree the object graph is built from. An empty address
// when the text is outside the lane: the caller canonicalizes the text.
fn store_put_text_lane(parsed cx.Document) (string, string) {
	if parsed.prolog.len != 0 || parsed.elements.len != 1 {
		return '', ''
	}
	if _ := parsed.doctype {
		return '', ''
	}
	hash, canonical := cx.cx_node_hash_doc(parsed.elements[0]) or { return '', '' }
	return canonical, hash
}

// (declared here, not beside its writer in the columnar-only file: ColState
// names it in every build)
// ColPartBuf — a part writer's working memory (cx-platform-store#99): the
// part's documents and their texts. A cx.Document is 272 bytes and its
// one-node element list its own allocation, so a part's list was ~0.3 KB a
// row built anew at every commit; the commit state holds one (ColState.pbuf),
// the writer refills it in place, and lets go of the rows it named once the
// part is written.
@[heap]
struct ColPartBuf {
mut:
	docs   []cx.Document
	bodies []string
}
