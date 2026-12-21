@[has_globals]
module store

import cxnet

import code {
	AuthzStore,
	NetHandle,
	arg_bytes,
	arg_string,
	authz_node_text,
	bus_int,
	bus_str,
	bytes_node,
	crypto_random_octets,
	crypto_string_node,
	el_attr_str,
	is_err_value,
	mk_attr,
	mk_err,
	net_close_id,
	net_h_write,
	net_handle_id,
	net_mut_handle,
	render_canonical,
	x25519_clamp,
	x25519_scalar_base_mult,
	xsp_decode_at,
	xsp_encode_one,
	xsp_payload_value,
	xsp_auth_child_text,
	crypto_ct_equal,
	xsp_m3_tenant,
}
import xsp {
	xsp_auth_stdlib_builtin,
}
import cx
import strings
import sync
import sync.stdatomic
import time
import net
import os
import crypto.sha256

// store_xsp_serve.v — the XSP STORE-PROFILE listener (I5 stream 4 W3;
// spec/03-approved/xap/xsp_store_profile.md §4.1). The third `cx store-serve`
// listener beside the store wire (transitional) and gRPC, destined to become THE store
// wire (store.md §6.4). The design is the fabric daemon's listener shape
// (fabric_service.v — the §11 profile template) over the ONE op core:
//
//   decode text-canonical verb envelope → store_stdlib_builtin_inner → reply
//
// which is exactly why the W7 three-listener parity gate is a framing-layer
// property, not a comparison of two op implementations.
//
// Lanes (L165, §4.1): verb ENVELOPES ride text frames carrying canonical CX;
// doc BODIES ride framed ast_bin imaged as `[body::bytes 0x…]` fields (the
// ast_bin round-trip reproduces the exact canonical text the content address
// hashes, so addresses stay byte-exact end to end); doc addresses in
// envelopes are tagged text (`sha2-256:<hex>`); OBJECT-wire addresses are
// varint-multihash bytes fields (`h::bytes=0x1220…` — the crypto-agility
// bijection, live on this wire, fail-closed on unregistered codes).
//
// Errors (L166, §4.2): the profile refuses with its own CXER5010–5018 rows;
// op-layer faults cross the wire VERBATIM (CXER11xx, the one ref-conflict
// code CXER1114) — never remapped onto a transport band. The the retired 17xx
// remapping is precisely the drift this listener retires. Absence is DATA
// (`present=false`), never an error frame.

// THE XSP CARRIAGE'S TWO TIME CONSTANTS (RULED: 1317-h). One literal
// `1000` used to serve both roles at seven sites, and its own comment at the
// accept site said so out loud: "idle tick: shutdown poll + handshake
// budget". They are not one quantity.
//
//   xsp_idle_tick_ms       how often an ESTABLISHED connection's blocking
//                          read wakes so the listener can notice a shutdown
//                          request. Bounds shutdown latency, so it stays
//                          small and it does not move.
//
//   xsp_handshake_budget_ms  how long a side will wait for the NEXT handshake
//                          message, from accept/dial until M4 is exchanged.
//                          Bounds attach latency under load, so it must be
//                          generous. After M4 both sides revert to the idle
//                          tick, so nothing in steady state moves with it.
//
// 5000 is not invented: the gRPC neighbour on this same box already names
// exactly that number for exactly this job — `grpc_client_read_deadline_ms`
// (`store_grpc_client.v:32`). MEASURED symptom the split fixes: the N=64
// served-writer bench row refuses its attach with `no M2`
// (`store_xsp_client.v` `xcl_connect_locked`) because a responder that is
// busy accepting 63 other writers cannot answer inside a shutdown-poll's
// worth of time — and the budget, not the poll, is the quantity that should
// have grown.
//
// The spec sentence this pair implements is `xsp.md` §7's handshake budget
// (freeze edit under this ruling): the budget is a property of the CARRIAGE,
// not of the store, and a client that does not see M2 within it refuses
// CXER1101.
pub const xsp_idle_tick_ms = 1000
pub const xsp_handshake_budget_ms = 5000

// HOW MANY DEADLINE-BOUNDED READS ONE HANDSHAKE TURN WILL MAKE
// (RULED: 1317-h, implementation consequence). A handshake turn's real
// ceiling is `reads × read_deadline_ms`, and both turn loops were written
// as `ticks < 10` against a 1000 ms deadline — a 10 s ceiling. Raising the
// deadline to the budget without touching the count would have multiplied
// that ceiling to 50 s, turning a fast refusal into a long hang, which the
// ruling asks for nowhere. So the count is derived from the budget instead
// and the ceiling is held where it was:
//
//   10 reads x 1000 ms (idle tick) = 10 s     <- before
//    2 reads x 5000 ms (budget)   = 10 s      <- after
//
// The change is therefore in WHERE the waiting happens, not in how much of
// it there is: one read now waits long enough for a loaded responder's M2,
// where ten short reads used to give up between them.
const xsp_handshake_turn_reads = 2

const sx_err_attach = 'cx-err:CXER5010' // E_XSP_STORE_ATTACH
const sx_err_wire = 'cx-err:CXER5011' // E_XSP_STORE_WIRE
const sx_err_unsupported = 'cx-err:CXER5012' // E_XSP_STORE_UNSUPPORTED
const sx_err_mount = 'cx-err:CXER5013' // E_XSP_STORE_MOUNT
const sx_err_credit = 'cx-err:CXER5014' // E_XSP_STORE_CREDIT
const sx_err_internal = 'cx-err:CXER5015' // E_XSP_STORE_INTERNAL
const sx_err_body = 'cx-err:CXER5016' // E_XSP_STORE_BODY
const sx_err_address = 'cx-err:CXER5017' // E_XSP_STORE_ADDRESS
const sx_err_admin = 'cx-err:CXER5018' // E_XSP_STORE_ADMIN

// The v1 op vocabulary, advertised by `capabilities` and refused-by-name on
// an unknown verb (never silently tolerated, xsp.md §6).
const sx_verbs = ['capabilities', 'get', 'put', 'delete', 'erase', 'modify', 'list', 'iter',
	'query', 'query-count', 'ft-search', 'graph', 'facets', 'feed', 'objects-have', 'objects-get', 'objects-put', 'docs-put', 'refs', 'refs-set', 'aliases',
	'aliases-set', 'log', 'status', 'gc', 'mounts', 'config-reload', 'session', 'put-blob', 'get-blob',
	'journal-read', 'journal-head',
	'journal-slice', 'journal-since', 'journal-query', 'journal-verify', 'journal-verify-slice',
	'journal-snapshot-verify', 'journal-fold', 'journal-fold-slice', 'journal-replay',
	'journal-dry-run', 'query-fold', 'query-map', 'journal-append', 'journal-append-all', 'group-step', 'group-change', 'group-transfer',
	'group-ingest', 'group-freeze', 'group-thaw', 'group-rids', 'group-image-now', 'group-image-part', 'group-erase', 'group-shred-status', 'group-status', 'doc-query', 'txn-begin', 'txn-read', 'txn-intent', 'txn-record', 'txn-resolve', 'txn-push', 'txn-check']

// the daemon's semantic token set, offered INSIDE the signed transcript
// (§4.4a; canonical sorted — the transcript signs bytes). `peer` is offered
// only by a daemon that designates a revocations journal (§7.1 — a token
// that cannot be served is never offered).
// sx_offer_tokens — every feature token a daemon may offer (the [offer withhold] check reads it)
const sx_offer_tokens = ['credit', 'peer', 'store-compute', 'store-delta', 'store-feed', 'store-journal',
	'store-journal-append', 'store-journal-served']

// sx_offer_features — the offer, without the tokens [xsp [offer withhold]] names
// (cx-platform-store#204); the transcript binds what is offered, so a withheld token is one the
// client reads as not confirmed, with the handshake otherwise unchanged
fn sx_offer_features(cfg XspConfig) string {
	all := sx_offer_features_all(cfg)
	if cfg.withhold_features == '' {
		return all
	}
	w := cfg.withhold_features.split(' ')
	return all.split(' ').filter(it !in w).join(' ')
}

fn sx_offer_features_all(cfg XspConfig) string {
	// S6 §4.3: `store-journal` gates the journal pushdown verb family —
	// transcript-bound (it changes verb vocabulary), offered unconditionally
	// (every mount can carry journal tenants). §4.4: `store-compute` gates
	// the document pushdown family the same way (every mount holds
	// documents). Canonical sorted order.
	if cfg.revocations_tenant != '' {
		return 'credit peer store-compute store-delta store-feed store-journal store-journal-append store-journal-served'
	}
	return 'credit store-compute store-delta store-feed store-journal store-journal-append store-journal-served'
}

// SxStream is one live result stream (list/iter/query): the materialized,
// pre-rendered event payloads plus the credit balance. Results ride `event`
// frames on the REQUEST's stream-id; the terminal frame carries the eos flag
// (xsp.md §2 bit1) and an `[eos count=N]` payload.
struct SxStream {
mut:
	items    []string // rendered event payload texts, in push order
	sent     int
	credits  i64
	windowed bool // false = unbounded (undeclared window, the pre-§5 posture)
	// waiting for room in the connection's outbound queue (§4.1: the queue
	// paces a stream; the writer resumes it as it drains the queue)
	paced bool
	// the query's scan is still running (cx-platform-store#55): its results
	// so far are pushed while room remains, no eos until it ends
	scanning bool
	// cx-platform-store#192 (trace): when the stream last pushed a result (unix ms; 0 = not yet)
	pushed_at i64
}

// SxConn is one connection: XSP-AUTH state until established, then the
// authenticated (principal, mount) pair plus its live result streams.
struct SxConn {
mut:
	id          int
	net_id      int
	handle      &NetHandle = unsafe { nil }
	out         chan &SxOutFrame
	// 1 while a stream waits for room in `out` (read by the writer without the lock)
	paced u64
	// journal-since waits the daemon holds for the peer (cx-platform-store#195): the peer waits
	// on the daemon's answer, so its silence meanwhile is not a lapse of its liveness window
	parked u64
	open        bool
	established bool
	principal   string
	mutual      bool // DID-proven initiator (false = admitted under the floor)
	mount       string
	// store.md §6.7 slice 2 (#1939): the visibility class this session is
	// bound to at attach ('' = the mount declares no lattice)
	vis_class string
	last_seen i64
	// xsp.md §5.1 (cx-platform-reference#22): the peer is not silent while the
	// daemon holds what it sent. `heard` is the moment the connection's reader
	// took in a frame, stored before it waits for srv.mu; `fed` the moment the
	// writer last delivered a frame to it (a result set the daemon is still
	// sending). Unix ms, atomic: read by the sweeper, written without the lock.
	heard u64
	fed   u64
	// cx-platform-store#55: 1 while the connection's reader holds a frame it took in —
	// waiting for srv.mu or being served under it; 1 once the reader has seen the peer
	// hang up and is on its way to close the connection. Atomic, written without the lock.
	holding u64
	gone    u64
	// cx-private#2036 (S7 piece 7): 1 once the connection's writer thread has
	// left (its queue closed or a write failed)
	wdone u64
	// cx-platform-store#90: how many of the connection's two threads, its reader and its
	// writer, have left; the second to leave frees the handle (sx_conn_leave),
	// so no thread is ever inside a TLS context that was freed. Atomic.
	left u64
	// cx-platform-store#26: how many of the peer's object-graph writes the daemon serves on
	// threads of their own, off srv.mu (sx_graph_write: waiting for the store's lock, staging,
	// the group commit's flush) — the peer waits for their answers. Atomic, written without the lock.
	graph u64
	// cx-platform-store#192: 1 while the connection's writer waits for srv.mu to push a paced
	// stream of the peer's again (sx_conn_wrote) — the daemon holds the peer's answer and waits for
	// its own lock. Atomic, written without the lock.
	wwait u64
	// cx-platform-store#192 (trace): where the connection's writer is — 0 waiting for a queued frame,
	// 1 writing one to the peer, 2 past the write (sx_conn_wrote). Atomic, written without the lock.
	wpos u64
	// cx-platform-store#192 (trace): frames queued for the writer, frames it wrote, their bytes
	t_pushed u64
	t_wrote  u64
	t_bytes  u64
	// writes the writer made on the socket (several queued frames leave in one)
	t_calls u64
	// cx-platform-store#192: > 0 while a verb of this connection completes on another thread and
	// pushes more frames after its reply under srv.mu (config-reload: the reply, then the fresh
	// advert). A ping then takes the locked path, so its pong follows everything that lock hold
	// pushed — off the lock it overtook the advert. Atomic, read without the lock.
	fence u64
	// cx-platform-store#192 (trace): when the reader took in the frame it holds (unix ms)
	held_since u64
	// cx-platform-store#58: 1 once the peer wrote a bulk docs-put on this connection
	// (cx-platform-store#88: or read sx_bulk_release_docs journal entries over it)
	bulk u64
	// cx-platform-store#88: the journal entries the streamed reads on this connection served
	read_entries int
	// cx-platform-store#59: the documents the peer wrote on this connection (docs-put), summed
	written int
	// cx-platform-store#58: a bulk docs-put's answer frame and its batch's size, held until the
	// connection's reader has run the batch's collection (sx_reader_release); reader-only
	release_reply []u8
	release_n     int
	created     i64
	// cx-platform-store#139 (DESIGN-139b A): the accept loop no longer takes srv.mu, so a
	// connection enters srv.conns at its first locked act (its M4's commit, or the first frame
	// served under srv.mu); set under srv.mu. `hs_gen` is the grants generation its attach was
	// decided on off the lock (sx_prove_offlock).
	registered bool
	hs_gen     int
	// the one pending handshake (M1 arrived, M3 awaited)
	has_pend      bool
	pend_m1       cx.Element
	pend_m2       cx.Element
	pend_eph_priv []u8
	// the handshake's key agreement and signatures, computed by the
	// connection's reader BEFORE it takes srv.mu (sx_attach_prepare); only
	// that reader touches these, so they need no lock
	pre_hello   bool
	pre_m2      cx.Element
	pre_eph     []u8
	pre_prove   bool
	pre_m4      cx.Element
	advert_due  bool
	// §4.4a transcript-confirmed sets (restated by `session`, never extended)
	confirmed_profiles string
	confirmed_features string
	streams            map[i64]&SxStream
	// W4 §6.1: the SESSION's authority basis + its live meters. nil = the
	// open posture (no [grants] configured — data verbs open, admin verbs
	// behind the CXER5018 mutual gate); non-nil = deny-by-default PEP.
	authz  &AuthzStore = unsafe { nil }
	meters map[string]&SxMeter
	// W5 §6.1: compiled-delegation id → source VC id — the map the PEP
	// consults to drop revoked-sourced authority at the next check.
	vc_of map[string]string
	// #986: the ids of the delegations compiled from `[xsp [grants …]]` — the
	// exact records a config re-fold replaces. Tracked explicitly rather than
	// recognized by shape, so a presented credential that happens to name its
	// delegation `grant-N` can never be mistaken for a config root.
	cfg_roots map[string]bool
}

@[heap]
pub struct StoreXspServer {
mut:
	mu        &sync.Mutex = unsafe { nil }
	// cx-platform-store#60: frame turns pass it, in arrival order, before srv.mu
	turns     SxTurnGate
	cfg       XspConfig
	ctx       ServeContext
	conns     map[int]&SxConn
	next_conn int
	// cx-platform-store#139 (DESIGN-139b A): connection ids taken by the accept loop without
	// srv.mu (atomic), and the handshake's view of the config — srv.cfg as last folded with its
	// grants generation, republished under hs_mu (inside srv.mu) whenever srv.cfg changes — so M2
	// and M4 are answered without srv.mu, which a 4,000-document docs-put turn holds whole
	conn_seq u64
	hs_mu    &sync.Mutex = unsafe { nil }
	hs_cfg   XspConfig
	hs_gen   int
	// W4 §5: live change-feed subscriptions, SERVER-level (a put on one
	// connection reaches subscribers on every other), keyed conn:stream.
	feeds map[string]&SxFeed
	// W5 §7a.1: the last config generation advertised — the sweeper's F3
	// watch re-advertises every established session when it moves.
	last_gen int
	// config-reload verbs between their apply and their reply: the sweep
	// leaves the generation they applied to the verb's own push, after its
	// reply (sx_config_reload_run)
	reloading int
	// #986: the last config generation whose `[xsp [grants …]]` table was
	// folded into srv.cfg + every live session. Idempotent per generation.
	grants_gen int
	// W5 §7: the daemon's revoked-set (vc-id → true), folded from its own
	// designated revocations journal and from every peer subscription.
	// Enforcement is LOCAL (§6.1): refuse at present; drop compiled-from-
	// revoked delegations at the next PEP check. Guarded by srv.mu.
	revoked map[string]bool
	// per-tenant fold cursor into the local revocations journal (seq).
	rev_folded map[string]int
	// cx-private#784 S2: the replication groups this daemon votes in
	groups &GroupServe = unsafe { nil }
	// a group read whose wait is done, re-dispatched past its gate
	// ('<conn>/<stream>'; under srv.mu)
	grp_gated map[string]bool
	// §5.5 (cx-platform-store#45): a doc-query's rows, read off the lock after
	// its read-at-T barrier, waiting for its stream to start (conn/stream)
	grp_doc_items map[string][]string
}

pub fn new_store_xsp_server(cfg XspConfig, ctx ServeContext) &StoreXspServer {
	return &StoreXspServer{
		mu:     sync.new_mutex()
		cfg:    cfg
		ctx:    ctx
		hs_mu:  sync.new_mutex()
		hs_cfg: cfg
	}
}

// sx_hs_snapshot — the config the handshake decides on, read without srv.mu (DESIGN-139b A), and
// the grants generation it was folded at. A server built without hs_mu (a test's literal) reads
// srv.cfg under srv.mu, as the handshake did before.
fn sx_hs_snapshot(mut srv StoreXspServer) (XspConfig, int) {
	if srv.hs_mu == unsafe { nil } {
		srv.mu.lock()
		cfg := srv.cfg
		gen := srv.grants_gen
		srv.mu.unlock()
		return cfg, gen
	}
	srv.hs_mu.lock()
	cfg := srv.hs_cfg
	gen := srv.hs_gen
	srv.hs_mu.unlock()
	return cfg, gen
}

// sx_hs_publish_locked republishes srv.cfg for the handshake after it changed. Caller holds
// srv.mu (the lock order is srv.mu, then hs_mu; the handshake takes hs_mu alone).
fn sx_hs_publish_locked(mut srv StoreXspServer) {
	if srv.hs_mu == unsafe { nil } {
		return
	}
	srv.hs_mu.lock()
	srv.hs_cfg = srv.cfg
	srv.hs_gen = srv.grants_gen
	srv.hs_mu.unlock()
}

// ── frame plumbing (the fabric shape: text after establishment, data-bin
//    during the handshake — the shipped $xsp-auth:* calculus exchanges M1–M4
//    as data-bin payloads) ─────────────────────────────────────────────────

pub fn sx_frame_text(ftype string, stream i64, payload_text string, eos bool) ?[]u8 {
	// the frame's bytes straight from the text's (xsp_frame_octets: the one
	// layout xsp_encode_one writes) — the frame is never imaged as a bytes
	// value in hex and read back on its way to the socket
	tcode := code.xsp_type_code_of(ftype) or { return none }
	// the text's own bytes, not a copy (.bytes()): xsp_frame_octets only reads them into the
	// frame it makes (cx-platform-store#59)
	return code.xsp_frame_octets(tcode, u64(stream), '', eos, false, unsafe { payload_text.str.vbytes(payload_text.len) }) or {
		return none
	}
}

fn sx_frame_bin(ftype string, stream i64, payload cx.Node) ?[]u8 {
	fr := cx.Element{
		name:  'frame'
		attrs: [mk_attr('type', ftype), mk_attr('stream', stream.str())]
		items: [
			cx.mk_element(cx.Element{
				name:  'payload'
				items: [payload]
			}),
		]
	}
	wire := xsp_encode_one(fr)
	if is_err_value(wire) {
		return none
	}
	return arg_bytes(wire)
}

// sx_send_locked enqueues frame bytes; a wedged outbound queue closes the
// connection rather than ever blocking the dispatch turn (the fabric rule).
fn sx_send_locked(mut srv StoreXspServer, conn_id int, b []u8) {
	mut c := srv.conns[conn_id] or { return }
	if !c.open {
		return
	}
	sx_out_push(mut c, b) or {
		eprintln('cx store-serve[xsp]: connection ${conn_id} outbound queue wedged — closing')
		sx_close_conn_locked(mut srv, conn_id)
	}
}

// SxOutFrame — one queued outbound frame (cx-platform-store#58). The queue is a buffered channel,
// and a channel's slot keeps the element it last carried until the slot is reused: with the frame's
// bytes in the slot, up to 1,024 frames the writer had already sent stayed reachable (a bulk load's
// 850 KB docs-put replies, all 100 of them live after the load). The slot carries this box instead,
// and the writer empties the box once the frame is sent, so a slot keeps a few bytes, never a frame.
@[heap]
struct SxOutFrame {
mut:
	b []u8
}

fn sx_out_queue() chan &SxOutFrame {
	return chan &SxOutFrame{cap: 1024}
}

fn sx_out_push(mut c SxConn, b []u8) ! {
	item := &SxOutFrame{
		b: b
	}
	if c.out.try_push(unsafe { voidptr(&item) }) != .success {
		return error('wedged')
	}
	stdatomic.add_u64(&c.t_pushed, 1)
}

// sx_out_pop answers the next queued frame's box; sx_out_sent empties it once the frame is written
fn sx_out_pop(mut c SxConn) ?&SxOutFrame {
	f := <-c.out or { return none }
	return f
}

fn sx_out_sent(mut f SxOutFrame) {
	f.b = []u8{}
}

// sx_out_try_pop takes the next queued frame's bytes without waiting when no writer runs on the
// queue (a test's read of what the writer would send): true and `b` the frame, false when empty
fn sx_out_try_pop(c &SxConn, mut b []u8) bool {
	if c.out.len == 0 {
		return false
	}
	mut f := <-c.out or { return false }
	b = unsafe { f.b }
	f.b = []u8{}
	return true
}

fn sx_reply_locked(mut srv StoreXspServer, conn_id int, stream i64, body string) {
	b := sx_frame_text('reply', stream, body, false) or { return }
	sx_send_locked(mut srv, conn_id, b)
}

fn sx_event_locked(mut srv StoreXspServer, conn_id int, stream i64, body string, eos bool) {
	b := sx_frame_text('event', stream, body, eos) or { return }
	sx_send_locked(mut srv, conn_id, b)
}

// sx_error_locked sends an `error` frame whose payload is the failure-channel
// value rendered canonical — profile rows and op-layer faults alike ride this
// one shape (error transparency, §4.1).
fn sx_error_locked(mut srv StoreXspServer, conn_id int, stream i64, err_node cx.Node) {
	b := sx_frame_text('error', stream, render_canonical(err_node), false) or { return }
	sx_send_locked(mut srv, conn_id, b)
}

fn sx_error_bin_locked(mut srv StoreXspServer, conn_id int, stream i64, err_node cx.Node) {
	b := sx_frame_bin('error', stream, err_node) or { return }
	sx_send_locked(mut srv, conn_id, b)
}

fn sx_reply_bin_locked(mut srv StoreXspServer, conn_id int, stream i64, payload cx.Node) {
	b := sx_frame_bin('reply', stream, payload) or { return }
	sx_send_locked(mut srv, conn_id, b)
}

// ── connection lifecycle (fabric's reader/writer-per-connection shape) ─────

pub fn store_xsp_accept_loop(mut srv StoreXspServer, server cx.Node, should_stop fn () bool) {
	for {
		mut lh := net_mut_handle(server) or { break }
		conn := cxnet.net_accept_real(mut lh)
		if is_err_value(conn) {
			// cx-platform-store#55 (the third cause): a fault on ONE connection —
			// reset while it waited in the backlog — ended this loop for good, and
			// the XSP listener accepted nothing more. Only a closed listener or a
			// stop ends it now.
			if svc_accept_fault_ends_loop(server, should_stop) {
				break
			}
			continue
		}
		if should_stop() {
			break
		}
		net_id := net_handle_id(conn) or { continue }
		mut h := net_mut_handle(conn) or { continue }
		h.read_deadline_ms = xsp_handshake_budget_ms // until M4 (RULED: 1317-h)
		// cx-platform-store#139 (DESIGN-139b A): no srv.mu here — behind a turn that holds it,
		// the new connection's reader was not even spawned, and its M1 sat unread past the
		// client's handshake budget ('xsp attach: no M2'). It enters srv.conns now if the lock
		// is free, else at its first locked act (sx_conn_register_locked).
		mut c := &SxConn{
			id:        int(C.atomic_fetch_add_u64(voidptr(&srv.conn_seq), 1) + 1)
			net_id:    net_id
			handle:    h
			out:       sx_out_queue()
			open:      true
			last_seen: sx_now_ms()
			heard:     u64(sx_now_ms())
			created:   sx_now_ms()
		}
		// entered in srv.conns at once when the lock is free (as before); behind a turn that
		// holds it, at its first locked act instead
		if srv.mu.try_lock() {
			sx_conn_register_locked(mut srv, mut c)
			srv.mu.unlock()
		}
		spawn sx_conn_writer(mut srv, mut c)
		spawn sx_conn_reader(mut srv, mut c)
	}
}

// a batched write carries the frames already queued, up to this many bytes (cx-platform-store#192)
const sx_write_batch = 65536

// sx_writer_batches — the daemon's writer sends the frames already queued in one write; always on
// (https://github.com/cx-home/cx-platform-store/issues/196: the #192 cause read's CX_STORE_X192
// arms are gone)
fn sx_writer_batches() bool {
	return true
}

fn sx_conn_writer(mut srv StoreXspServer, mut c SxConn) {
	batching := sx_writer_batches()
	mut batch := []u8{}
	for {
		mut f := sx_out_pop(mut c) or { break } // queue closed on teardown
		stdatomic.store_u64(&c.wpos, 1)
		w0 := sx_now_ms()
		mut frames := 1
		mut bytes := f.b.len
		mut failed := false
		if batching && c.out.len > 0 && f.b.len < sx_write_batch {
			// the frames already queued leave in ONE write: a stream's 32,000 results were 32,000
			// sends, each its own segment on the wire (TCP_NODELAY), and on box-p one such stream in
			// eight then stood 30 s with its last 660 KB unsent in the kernel's send buffer
			// (cx-platform-store#192, box-p-rs192do; with this, none in box-p-rs192dp)
			if batch.cap == 0 {
				batch = []u8{cap: sx_write_batch}
			}
			batch.clear()
			batch << f.b
			sx_out_sent(mut f)
			for batch.len < sx_write_batch && c.out.len > 0 {
				mut g := sx_out_pop(mut c) or { break }
				batch << g.b
				sx_out_sent(mut g)
				frames++
			}
			bytes = batch.len
			net_h_write(mut c.handle, batch) or { failed = true }
			if c.out.len == 0 {
				batch = []u8{} // an idle connection keeps no batch buffer
			}
		} else {
			net_h_write(mut c.handle, f.b) or { failed = true }
			sx_out_sent(mut f)
		}
		if failed {
			srv.mu.lock()
			sx_close_c_locked(mut srv, mut c)
			srv.mu.unlock()
			break
		}
		if sx_now_ms() - w0 > 1000 && sx_t192_on() {
			sx_t192('daemon: the writer of connection ${c.id} stood ${sx_now_ms() - w0} ms in one write of ${bytes} bytes (the peer not reading)')
		}
		stdatomic.add_u64(&c.t_calls, 1)
		stdatomic.add_u64(&c.t_wrote, frames)
		stdatomic.add_u64(&c.t_bytes, bytes)
		stdatomic.store_u64(&c.fed, u64(sx_now_ms()))
		stdatomic.store_u64(&c.wpos, 2)
		sx_conn_wrote(mut srv, mut c)
		stdatomic.store_u64(&c.wpos, 0)
	}
	stdatomic.store_u64(&c.wdone, 1)
	sx_conn_leave(c)
}

// sx_conn_leave — the connection's reader or writer is done with its handle;
// the second of the two to leave frees it. The reader used to free it once the
// writer had left or after 5 s, whichever came first: a writer still queued
// for srv.mu (sx_conn_wrote, behind a turn that holds the lock 12-40 s) then
// took the frames still queued (a closed channel still yields them) and wrote
// them into the handle being freed (a window found while chasing
// cx-platform-store#90, whose crash is V's mbedtls buffer release).
fn sx_conn_leave(c &SxConn) {
	if C.atomic_fetch_add_u64(voidptr(&c.left), 1) == 1 {
		net_close_id(c.net_id)
	}
}

// sx_now_ms — the wall clock in unix milliseconds, read from the UTC clock (cx-platform-store#59).
// A local-clock stamp (time.now, then .unix_milli) reads the local zone twice on macOS (darwin_now's
// localtime_r, then Time.unix's time.offset), and localtime_r's notify_check_tz took ~0.3 ms on
// about one write in eleven: the frame stamps (heard, last_seen, fed) were write-1's p99. A unix
// stamp does not depend on the zone.
@[inline]
fn sx_now_ms() i64 {
	return time.utc().unix_milli()
}

fn sx_conn_reader(mut srv StoreXspServer, mut c SxConn) {
	for {
		if !sx_reader_turn(mut srv, mut c) {
			break
		}
		// cx-platform-store#58: a bulk docs-put's answer waits here, where the reader holds
		// nothing of its frame (sx_reader_turn has returned), for the collection that returns
		// the batch's pages (sx_reader_release)
		if c.release_n > 0 {
			sx_reader_release(mut srv, mut c)
		}
	}
	// the reader closes the connection itself (the peer hung up, or its framing broke):
	// the sweeper does not log it as a liveness miss while this waits for the lock
	stdatomic.store_u64(&c.gone, 1)
	srv.mu.lock()
	sx_close_c_locked(mut srv, mut c)
	srv.mu.unlock()
	// cx-platform-store#61: the release first — it needs neither the handle nor the writer, and
	// the peer that has gone reads the daemon's resident set next (the wait below sleeps in
	// 10 ms steps)
	sx_conn_closed_release(c)
	// the reader is out of its read: the handle is freed by the last of the
	// reader and the writer to leave (sx_close_conn_locked only woke them)
	sx_conn_leave(c)
}

// sx_reader_turn reads and serves one frame, or one idle tick: false when the reader is done (the
// peer hung up, the framing broke, the handshake expired, the daemon is shutting down). The frame's
// bytes, its decoded tree and the request in it live in this call's own stack frame (never inlined),
// so once it returns no word of the reader's names them (cx-platform-store#58, store.md §10.1)
@[noinline]
fn sx_reader_turn(mut srv StoreXspServer, mut c SxConn) bool {
	st, raw := xsp_read_frame(mut c.handle, srv.cfg.max_frame_bytes)
	match st {
		.idle {
			if svc_shutdown_requested() {
				return false
			}
			return sx_reader_idle(mut srv, mut c)
		}
		.closed {
			return false
		}
		.frame {
			node := xsp_decode_at(raw, 0)
			if !node.is_element() {
				return false
			}
			fe := node.element()
			if fe.name != 'frame' {
				return false // decode err element: broken framing, tear down
			}
			// heard before the lock: a frame that waits for srv.mu has arrived
			stdatomic.store_u64(&c.heard, u64(sx_now_ms()))
			// held until the turn on it ends: no window lapses while it waits (#55)
			stdatomic.store_u64(&c.held_since, u64(sx_now_ms()))
			stdatomic.store_u64(&c.holding, 1)
			if !c.established {
				sx_attach_prepare(mut srv, mut c, fe)
				// cx-platform-store#139 (DESIGN-139b A): M2, and M4 for an attach with no
				// presentation, are answered here without srv.mu; anything else (a refusal, a
				// [vp]) takes the locked path below as before
				if sx_attach_offlock(mut srv, mut c, fe) {
					stdatomic.store_u64(&c.holding, 0)
					return c.open
				}
			}
			// cx-platform-store#192: a ping on a registered connection is answered here, off the
			// turn gate and srv.mu. Every client that waits on an answer pings at a third of the
			// window (xsp.md §5.1); taken as locked turns, those pings queued ahead of the
			// sweeper and a paced stream's writer resume on srv.mu (an unfair lock) — box-p, trace
			// 8c554bcf: the sweeper waited 5-7 s for srv.mu and a query stream stood 30 s with 286
			// pings in its wait. A pong touches nothing srv.mu guards: `heard` is stamped above and
			// the outbound queue is the connection's own channel; a full queue takes the locked
			// path, which closes the connection as wedged
			if c.established && c.registered && stdatomic.load_u64(&c.fence) == 0
				&& el_attr_str(fe, 'type') == 'ping' {
				if b := sx_pong_bytes(fe, el_attr_str(fe, 'stream').i64()) {
					mut queued := true
					sx_out_push(mut c, b) or { queued = false }
					if queued {
						stdatomic.store_u64(&c.holding, 0)
						return c.open
					}
				}
			}
			// cx-platform-store#60: frame turns take srv.mu in arrival order (SxTurnGate)
			srv.turns.enter()
			srv.mu.lock()
			if !c.open {
				srv.mu.unlock()
				srv.turns.leave()
				return false
			}
			sx_conn_register_locked(mut srv, mut c)
			c.last_seen = sx_now_ms()
			locked_at := c.last_seen
			sx_dispatch_locked(mut srv, mut c, fe)
			if sx_now_ms() - locked_at > 1000 && sx_t192_on() {
				sx_trace_long_turn(c.id, fe, sx_now_ms() - locked_at)
			}
			// the window runs again from the end of the daemon's own turn on the
			// frame: the time it spent serving it is not the peer's silence
			c.last_seen = sx_now_ms()
			stdatomic.store_u64(&c.holding, 0)
			srv.mu.unlock()
			srv.turns.leave()
			if c.advert_due {
				c.advert_due = false
				spawn sx_send_advert(mut srv, c.id, c.mount, true)
			}
		}
	}
	return true
}

// sx_trace_long_turn — a frame turn that held srv.mu over 1 s names itself: the connection, the
// frame type and stream, the verb and its size (cx-platform-store#192 trace: who holds srv.mu
// while the sweeper and a paced writer wait seconds for it)
fn sx_trace_long_turn(conn_id int, fe cx.Element, held i64) {
	mut verb := '?'
	if v := xsp_payload_value(fe) {
		if v.is_element() {
			ve := v.element()
			verb = '${ve.name} (${ve.items.len} items)'
		}
	}
	sx_t192('daemon: a ${el_attr_str(fe, 'type')} turn of connection ${conn_id} on stream ${el_attr_str(fe, 'stream')} held srv.mu ${held} ms: ${verb}')
}

// sx_reader_idle — the reader's idle tick (no frame for xsp_idle_tick_ms): true while the
// connection is open and, before its attach, inside the handshake budget.
// cx-private#2070: its wait for srv.mu (behind a long turn) is the daemon's lock — a frame the
// peer sends meanwhile sits unread in the socket and `heard` cannot move — so the reader holds
// the connection while it waits, and the window resumes with the silence it had before the wait
// (xsp.md §5.1: the window is the peer's silence, never the daemon's own work or its lock)
fn sx_reader_idle(mut srv StoreXspServer, mut c SxConn) bool {
	before := sx_now_ms()
	stdatomic.store_u64(&c.holding, 1)
	srv.mu.lock()
	sx_conn_resume(mut c, before, sx_now_ms())
	stdatomic.store_u64(&c.holding, 0)
	alive := c.open
	expired := !c.established && sx_now_ms() - c.created > srv.cfg.handshake_ms
	srv.mu.unlock()
	return alive && !expired
}

// sx_reader_release runs the collection a bulk docs-put owes, then sends its held answer
// (cx-platform-store#58, store.md §10.1): the reader has returned from the turn that served the
// batch, so the frame, its request and every document decoded from it are garbage to this
// collection — run inside the verb it kept them all live (the frame is the reader's until the turn
// ends: 57 MB of a 174 MB live heap after reference#22's last batch, freed only at the close)
// cx-private#2070: the peer waits for that answer — the collection and the wait for srv.mu are the
// daemon's, so the reader holds the connection until the answer is queued, and the window runs
// again from there
fn sx_reader_release(mut srv StoreXspServer, mut c SxConn) {
	n := c.release_n
	c.release_n = 0
	stdatomic.store_u64(&c.holding, 1)
	sx_bulk_release(n)
	srv.mu.lock()
	b := c.release_reply
	c.release_reply = []u8{}
	sx_send_locked(mut srv, c.id, b)
	c.last_seen = sx_now_ms()
	stdatomic.store_u64(&c.holding, 0)
	srv.mu.unlock()
}

// sx_conn_resume — after a wait for srv.mu that began at `before` and ended at `after`, the
// peer's window resumes with the silence it had at `before`: `heard` moves on by the wait, never
// past `after` (cx-private#2070). Caller holds srv.mu (sx_conn_last_heard reads last_seen).
fn sx_conn_resume(mut c SxConn, before i64, after i64) {
	mut quiet := before - sx_conn_last_heard(c)
	if quiet < 0 {
		quiet = 0
	}
	resume := after - quiet
	if resume > i64(stdatomic.load_u64(&c.heard)) {
		stdatomic.store_u64(&c.heard, u64(resume))
	}
}

// sx_conn_bulk_mark notes a bulk docs-put on the connection (cx-platform-store#58)
// and the documents it has written so far: single writes add up, as streamed reads do (#59)
fn sx_conn_bulk_mark(mut c SxConn, n int) {
	c.written += n
	if n >= sx_bulk_release_docs || c.written >= sx_bulk_release_docs {
		stdatomic.store_u64(&c.bulk, 1)
	}
}

// sx_conn_read_mark counts the journal entries a streamed read served on the connection
// (cx-platform-store#88): a reader paging a long stream leaves the collector's pool at the
// burst's high water, and an idle daemon runs no cycle that would trim it, so a connection
// that has read sx_bulk_release_docs entries releases at its close as a bulk writer's does
fn sx_conn_read_mark(mut c SxConn, n int) {
	c.read_entries += n
	if c.read_entries >= sx_bulk_release_docs {
		stdatomic.store_u64(&c.bulk, 1)
	}
}

// sx_conn_closed_release returns the collector's idle pages when a connection that wrote in bulk has
// closed (store.md §10.1 Resident memory, cx-platform-store#58): its last batch's request, frame and
// answer become garbage only at the close, and an idle daemon runs no cycle that would trim them.
// A connection that read in bulk (cx-platform-store#88) also returns the pages its reads faulted in
// of the stores' mapped files (store_read_release), which nothing else renews while no one writes.
fn sx_conn_closed_release(c &SxConn) {
	if c.read_entries >= sx_bulk_release_docs {
		store_read_release()
	}
	if stdatomic.load_u64(&c.bulk) != 0 {
		gc_collect()
	}
}

fn sx_close_conn_locked(mut srv StoreXspServer, conn_id int) {
	mut c := srv.conns[conn_id] or { return }
	if !c.open {
		return
	}
	if sx_t192_on() {
		sx_t192('daemon: connection ${conn_id} closes (${sx_conn_counts(c)}; gone ${stdatomic.load_u64(&c.gone)})')
	}
	c.open = false
	c.out.close()
	sx_wake_conn(c)
	srv.conns.delete(conn_id) // stream state dies with the connection
	mut dead := []string{}
	for key, f in srv.feeds {
		if f.conn_id == conn_id {
			dead << key
		}
	}
	for key in dead {
		srv.feeds.delete(key)
	}
}

// sx_close_c_locked closes the connection `c` whether or not it has entered srv.conns
// (cx-platform-store#139, DESIGN-139b A: a connection torn down mid-handshake never did, and its
// queue must still close so its writer leaves and the handle is freed). Caller holds srv.mu.
fn sx_close_c_locked(mut srv StoreXspServer, mut c SxConn) {
	if c.registered {
		sx_close_conn_locked(mut srv, c.id)
		return
	}
	if !c.open {
		return
	}
	c.open = false
	c.out.close()
	sx_wake_conn(c)
}

// sx_conn_register_locked enters `c` in srv.conns at its first locked act (DESIGN-139b A).
// Caller holds srv.mu.
fn sx_conn_register_locked(mut srv StoreXspServer, mut c SxConn) {
	if c.registered || !c.open {
		return
	}
	c.registered = true
	srv.conns[c.id] = c
}

// sx_wake_conn ends a connection from any thread without freeing it: a
// shutdown(2) of its socket returns its reader from its read and fails its
// writer's next write, and the reader frees the handle (sx_conn_reader).
// cx-private#2036 (S7 piece 7): the sweeper's net_close_id freed a TLS
// connection's mbedtls context while its reader was reading it (signal 11 in
// net_tls_bound_read). A handle with no socket to shut is closed as before.
fn sx_wake_conn(c &SxConn) {
	h := c.handle
	if h != unsafe { nil } {
		if h.ssl != unsafe { nil } {
			net.shutdown(h.ssl.handle)
			return
		}
		if h.conn != unsafe { nil } {
			net.shutdown(h.conn.sock.handle)
			return
		}
	}
	net_close_id(c.net_id)
}

// sx_conn_last_heard — the latest of the frame the daemon last took in (its
// reader, before the lock), the end of its own turn on that frame, and its last
// delivery to the peer (xsp.md §5.1: the window is the peer's silence, never
// the daemon's own work or its lock)
fn sx_conn_last_heard(c &SxConn) i64 {
	mut t := c.last_seen
	h := i64(stdatomic.load_u64(&c.heard))
	if h > t {
		t = h
	}
	f := i64(stdatomic.load_u64(&c.fed))
	if f > t {
		t = f
	}
	return t
}

// sx_conn_silent — the sweeper's test: an established connection whose peer has
// been silent past the window (xsp.md §5.1)
// — never one whose reader holds a frame it took in (waiting for srv.mu behind long turns
// or being served: the daemon's lock and work, however long), never one whose reader saw the
// peer hang up (it closes the connection itself; the peer did not miss the window)
fn sx_conn_silent(c &SxConn, now i64, window i64) bool {
	if stdatomic.load_u64(&c.holding) != 0 || stdatomic.load_u64(&c.gone) != 0
		|| stdatomic.load_u64(&c.graph) != 0 || stdatomic.load_u64(&c.wwait) != 0
		|| stdatomic.load_u64(&c.parked) != 0 {
		return false
	}
	return c.established && sx_conn_quiet(c, now) > window && !sx_conn_unread(c)
}

// sx_conn_quiet — the connection's silence at `now`, less the part of it a bulk release's
// collection took (cx-platform-store#192): that collection stops every reader, and one that has
// read the peer's frame into its buffer but not yet stamped `heard` reads as silent to a sweeper
// that runs first once the threads resume (k r10 at 851a2089: three connections swept at once,
// nothing unread in their sockets). The collection is the daemon's own work, never the peer's
// silence (xsp.md §5.1); one still running counts up to `now`.
fn sx_conn_quiet(c &SxConn, now i64) i64 {
	h := sx_conn_last_heard(c)
	mut quiet := now - h
	st := i64(stdatomic.load_u64(&sx_gc_mark.started))
	if st == 0 {
		return quiet
	}
	mut en := i64(stdatomic.load_u64(&sx_gc_mark.ended))
	if en < st || en > now {
		en = now
	}
	from := if st > h { st } else { h }
	if en > from {
		quiet -= en - from
	}
	return quiet
}

// sx_conn_unread — bytes the peer sent wait unread in the connection's socket: they have ARRIVED,
// so the peer is not silent (xsp.md §5.1), whatever kept the reader from taking them in
// (cx-platform-store#139, DESIGN-139b cause B: a stop-the-world collection after another
// session's bulk turn froze every reader, a heartbeating holder's pings waited in its socket, and
// the sweeper, running first once the threads resumed, swept it 'silent 511 ms, window 300 ms').
// Bytes the reader has taken in are its own (a peer that stops mid-frame stays silent), and the
// TLS context is never touched here (the reader owns it, cx-private#2036): the socket's count only.
// Asked only of a connection already past its window, under srv.mu (its handle is live while the
// connection is in srv.conns: the reader and writer leave only after sx_close_conn_locked).
fn sx_conn_unread(c &SxConn) bool {
	h := c.handle
	if h == unsafe { nil } {
		return false
	}
	if h.ssl != unsafe { nil } {
		return os.fd_is_pending(h.ssl.handle)
	}
	if h.conn != unsafe { nil } {
		return os.fd_is_pending(h.conn.sock.handle)
	}
	return false
}

// sx_conn_graph_begin marks an object-graph write of the peer's as the daemon's to answer
// (cx-platform-store#26): the reader's turn ends when sx_graph_write's thread takes it, and
// the write's wait for the store's lock and its flush is not the peer's silence
fn sx_conn_graph_begin(mut c SxConn) {
	stdatomic.add_u64(&c.graph, 1)
}

// sx_conn_graph_end — the graph write is answered at `now`: the window runs again from the
// answer, as it does from the end of a turn under srv.mu. Caller holds srv.mu.
fn sx_conn_graph_end(mut c SxConn, now i64) {
	if now > c.last_seen {
		c.last_seen = now
	}
	stdatomic.sub_u64(&c.graph, 1)
}

// sx_conn_sweep_state — what the sweeper saw of a connection it closes (cx-platform-store#192):
// the stamps against the sweep's clock, the frames the daemon still holds for the peer (its
// outbound queue, a paced stream), its open streams, and how late the sweep woke against its
// 250 ms sleep and how long it waited for srv.mu: a late wake with every session at the same
// silence is a pause of the daemon's; an on-time wake with frames still queued is the daemon's
// own unsent answer
fn sx_conn_sweep_state(c &SxConn, now i64, late i64, lockwait i64) string {
	return 'seen -${now - c.last_seen} heard -${now - i64(stdatomic.load_u64(&c.heard))} fed -${now - i64(stdatomic.load_u64(&c.fed))} queued ${c.out.len} paced ${stdatomic.load_u64(&c.paced)} streams ${c.streams.len} holding ${stdatomic.load_u64(&c.holding)} graph ${stdatomic.load_u64(&c.graph)} wwait ${stdatomic.load_u64(&c.wwait)} wpos ${stdatomic.load_u64(&c.wpos)} wdone ${stdatomic.load_u64(&c.wdone)} rbuf ${sx_conn_rbuf(c)}; sweep late ${late} ms, lock wait ${lockwait} ms; ${sx_gc_mark_state(now)}'
}

// sx_conn_rbuf — the bytes the connection's reader has taken in from its socket and not yet parsed
// (cx-platform-store#192 trace: a reader stopped between its read and its frame's `heard` stamp)
fn sx_conn_rbuf(c &SxConn) int {
	h := c.handle
	if h == unsafe { nil } {
		return -1
	}
	return h.rbuf.len
}

// SxGcMark — the last collection a bulk release ran (cx-platform-store#192 trace: whether a
// stop-the-world collection froze every reader across a sweep)
struct SxGcMark {
mut:
	started u64
	ended   u64
}

const sx_gc_mark = &SxGcMark{}

fn sx_gc_mark_state(now i64) string {
	st := i64(stdatomic.load_u64(&sx_gc_mark.started))
	en := i64(stdatomic.load_u64(&sx_gc_mark.ended))
	if st == 0 {
		return 'no bulk collection yet'
	}
	if en < st {
		return 'a bulk collection running since -${now - st} ms'
	}
	return 'last bulk collection -${now - st} ms, ${en - st} ms long'
}

// sx_conn_counts — the connection's queue and streams in numbers (cx-platform-store#192 trace)
fn sx_conn_counts(c &SxConn) string {
	now := sx_now_ms()
	mut sts := []string{}
	for sid, st in c.streams {
		sts << '${sid}: sent ${st.sent} of ${st.items.len} paced ${st.paced} scanning ${st.scanning} windowed ${st.windowed} credits ${st.credits} pushed -${now - st.pushed_at}'
	}
	return 'frames pushed ${stdatomic.load_u64(&c.t_pushed)} wrote ${stdatomic.load_u64(&c.t_wrote)} bytes ${stdatomic.load_u64(&c.t_bytes)} queued ${c.out.len} paced ${stdatomic.load_u64(&c.paced)} wwait ${stdatomic.load_u64(&c.wwait)} wpos ${stdatomic.load_u64(&c.wpos)} fed -${now - i64(stdatomic.load_u64(&c.fed))} heard -${now - i64(stdatomic.load_u64(&c.heard))}; streams [${sts.join('; ')}]'
}

// sx_conn_unsent — the results the connection's open streams hold not yet queued (cx-platform-store#192)
fn sx_conn_unsent(c &SxConn) int {
	mut n := 0
	for _, st in c.streams {
		n += st.items.len - st.sent
	}
	return n
}

// sx_sweep_trace_passes — the sweeps that ran the #192 trace pass (read by
// store_xsp_trace_quiet_196_test.v: none without CX_STORE_TRACE_192)
__global sx_sweep_trace_passes = u64(0)

// sx_sweep_trace_locked — the sweeper's cx-platform-store#192 trace pass, under srv.mu, only with
// CX_STORE_TRACE_192 set (https://github.com/cx-home/cx-platform-store/issues/196): a stream with
// results unsent and nothing written for 2 s, a writer silent 3 s with frames queued, a stream that
// pushed nothing for 3 s, a reader holding one frame 2 s — to the trace file, never the daemon's
// log (a windowed stream waiting on its peer's credits is normal operation)
fn sx_sweep_trace_locked(mut srv StoreXspServer, now i64, late i64, dead []int, mut stall_said map[int]bool, mut stale_said map[string]bool) {
	stdatomic.add_u64(&sx_sweep_trace_passes, 1)
	for id in stall_said.keys() {
		if id !in srv.conns {
			stall_said.delete(id)
		}
	}
	for key in stale_said.keys() {
		if key.before(':').int() !in srv.conns {
			stale_said.delete(key)
		}
	}
	for id, c in srv.conns {
		if dead.contains(id) {
			continue
		}
		state := sx_conn_sweep_state(c, now, late, sx_now_ms() - now)
		fed := now - i64(stdatomic.load_u64(&c.fed))
		if fed > 2000 && fed <= 2250 && sx_conn_unsent(c) > 0 {
			sx_t192('daemon: connection ${id} wrote nothing for ${fed} ms, ${sx_conn_unsent(c)} results unsent (${state})')
		}
		if fed > 3000 && id !in stall_said && (c.out.len > 0 || sx_conn_unsent(c) > 0) {
			stall_said[id] = true
			sx_t192('daemon: connection ${id} writer silent ${fed} ms with ${c.out.len} frames queued; gate serving ${stdatomic.load_u64(&srv.turns.serving)} next ${stdatomic.load_u64(&srv.turns.next)} (${sx_conn_counts(c)}; ${state})')
		}
		for sid, st in c.streams {
			if st.pushed_at > 0 && now - st.pushed_at > 3000 && (st.sent < st.items.len || st.scanning) && '${id}:${sid}' !in stale_said {
				stale_said['${id}:${sid}'] = true
				sx_t192('daemon: connection ${id} stream ${sid} pushed nothing for ${now - st.pushed_at} ms (${sx_conn_counts(c)}; gate serving ${stdatomic.load_u64(&srv.turns.serving)} next ${stdatomic.load_u64(&srv.turns.next)})')
			}
		}
		h := now - i64(stdatomic.load_u64(&c.held_since))
		if stdatomic.load_u64(&c.holding) != 0 && h > 2000 && h <= 2250 {
			sx_t192('daemon: connection ${id} reader holds a frame ${h} ms (${state})')
		}
	}
}

// store_xsp_liveness_sweeper enforces the §5.1 liveness window: a peer silent
// past `liveness-ms` is DEAD and its connection (with all stream state) is
// torn down. Any inbound frame refreshes the window; ping is the idle
// keepalive.
pub fn store_xsp_liveness_sweeper(mut srv StoreXspServer) {
	// cx-platform-store#192 trace (CX_STORE_TRACE_192 only): the connections and streams already
	// said, once each; pruned to the open connections at each traced sweep
	mut stall_said := map[int]bool{}
	mut stale_said := map[string]bool{}
	for {
		if svc_shutdown_requested() {
			return
		}
		slept0 := sx_now_ms()
		time.sleep(250 * time.millisecond)
		now := sx_now_ms()
		srv.mu.lock()
		if sx_now_ms() - now > 1000 && sx_t192_on() {
			sx_t192('daemon: the sweeper waited ${sx_now_ms() - now} ms for srv.mu')
		}
		mut dead := []int{}
		mut silent := []i64{}
		mut why := []string{}
		for id, c in srv.conns {
			if sx_conn_silent(c, now, srv.cfg.liveness_ms) {
				dead << id
				silent << now - sx_conn_last_heard(c)
				why << sx_conn_sweep_state(c, now, now - slept0 - 250, sx_now_ms() - now)
			}
		}
		if sx_t192_on() {
			sx_sweep_trace_locked(mut srv, now, now - slept0 - 250, dead, mut stall_said, mut
				stale_said)
		}
		for i, id in dead {
			eprintln('cx store-serve[xsp]: connection ${id} missed the liveness window (silent ${silent[i]} ms, window ${srv.cfg.liveness_ms} ms) — closing (${why[i]})')
			sx_t192('daemon: connection ${id} missed the liveness window (silent ${silent[i]} ms, window ${srv.cfg.liveness_ms} ms) — closing (${why[i]})')
			sx_close_conn_locked(mut srv, id)
		}
		// W4 §5: the cross-listener wake — writes landing through store-wire/gRPC
		// (or embedded, on a shared mount) reach feed subscribers here.
		sx_pump_all_feeds_locked(mut srv)
		// #986: the grant-table watch — a reload applied through ANY listener
		// re-folds `[xsp [grants …]]` into every live session, so an IDLE
		// session's authority narrows within one sweep even if it never sends
		// another verb. The dispatch entry runs the same fold, which is what
		// makes the next call deterministic rather than sweep-timed.
		sx_refold_grants_locked(mut srv)
		// W5 §7a.1: the F3 generation watch — a reload applied through ANY
		// listener re-advertises every established session.
		sx_readvertise_locked(mut srv)
		// W5 §7.1: fold the local revocations journal into the revoked-set.
		sx_fold_local_revocations_locked(mut srv)
		srv.mu.unlock()
	}
}

// ── dispatch ───────────────────────────────────────────────────────────────

// sx_pong_bytes — §5.1: a pong echoes the ping's stream-id and payload verbatim (opaque echo)
fn sx_pong_bytes(fe cx.Element, stream i64) ?[]u8 {
	if pv := xsp_payload_value(fe) {
		if el_attr_str(fe, 'binary') == 'true' {
			return sx_frame_bin('pong', stream, pv)
		}
		txt := arg_string(pv) or { '' }
		return sx_frame_text('pong', stream, txt, false)
	}
	return sx_frame_text('pong', stream, '', false)
}

fn sx_dispatch_locked(mut srv StoreXspServer, mut c SxConn, fe cx.Element) {
	// #986: fold any applied grant-table reload BEFORE this frame is decided —
	// the revoked principal's NEXT call refuses, deterministically, rather than
	// waiting on the 250 ms liveness sweep. Idempotent per generation, so the
	// steady-state cost is one integer compare (plus the box's generation read)
	// per frame.
	sx_refold_grants_locked(mut srv)
	ftype := el_attr_str(fe, 'type')
	stream := el_attr_str(fe, 'stream').i64()
	if ftype == 'ping' {
		b := sx_pong_bytes(fe, stream) or { return }
		sx_send_locked(mut srv, c.id, b)
		return
	}
	if ftype == 'credit' {
		// §5.2: grants N credits on the result stream named by the frame's
		// stream-id. Transcript-negotiated (`credit` confirmed at attach).
		if !c.established {
			sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_attach,
				'E_XSP_STORE_ATTACH: credit before attach'))
			return
		}
		n := xsp_payload_value(fe) or { bus_int(0) }
		// a data-bin scalar payload decodes wrapped — unwrap it.
		inner := if n.is_element() && n.element().items.len > 0 { n.element().items[0] } else { n }
		mut grant := i64(0)
		if inner.is_scalar_node() {
			v := inner.scalar_node().value
			if v.is_int() {
				grant = v.int_value()
			}
		}
		if grant < 1 {
			sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_credit,
				'E_XSP_STORE_CREDIT: credit frame payload must be an integer ≥ 1'))
			return
		}
		mut s := c.streams[stream] or {
			// a feed subscription on this stream-id replenishes the same way
			fk := sx_feed_key(c.id, stream)
			mut f := srv.feeds[fk] or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_credit,
					'E_XSP_STORE_CREDIT: credit on unknown stream ${stream}'))
				return
			}
			f.credits += grant
			sx_pump_feed_locked(mut srv, fk)
			return
		}
		s.credits += grant
		sx_pump_stream_locked(mut srv, mut c, stream)
		return
	}
	if ftype == 'cancel' {
		// §4.1: cancel aborts a result stream; the server acknowledges with a
		// terminal eos event (`cancelled=true`) so the client knows the stream
		// is closed server-side. Cancel on an unknown stream is ignored — the
		// benign race against an in-flight eos.
		if !c.established {
			sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_attach,
				'E_XSP_STORE_ATTACH: cancel before attach'))
			return
		}
		if s := c.streams[stream] {
			sx_event_locked(mut srv, c.id, stream, '[eos count=${s.sent} cancelled=true]',
				true)
			c.streams.delete(stream)
		} else if f := srv.feeds[sx_feed_key(c.id, stream)] {
			// a feed has no natural end — cancel IS its termination (§5.2)
			sx_event_locked(mut srv, c.id, stream, '[eos count=${f.sent} cancelled=true]',
				true)
			srv.feeds.delete(sx_feed_key(c.id, stream))
		}
		return
	}
	if ftype != 'request' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
			'E_XSP_STORE_WIRE: clients send request/cancel/credit/ping frames (got ${ftype})'))
		return
	}
	payload := xsp_payload_value(fe) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
			'E_XSP_STORE_WIRE: request frame has no payload'))
		return
	}
	if !c.established {
		sx_attach_locked(mut srv, mut c, stream, payload)
		return
	}
	// §4.8 demotion rule: a non-empty frame principal must equal the session
	// principal byte-for-byte; empty inherits it. The identity model's code
	// rides verbatim (it is not a store-profile row).
	fp := el_attr_str(fe, 'principal')
	if fp != '' && fp != c.principal {
		sx_error_locked(mut srv, c.id, stream, mk_err('cx-err:CXER-XSP-AUTH-PRINCIPAL-MISMATCH',
			'E_XSP_STORE: frame principal "${fp}" ≠ session principal "${c.principal}" (§4.8)'))
		return
	}
	// §5.1: a post-attach presentation rides the control channel as a binary
	// [xsp-auth phase=present [vp …]] message — late grants extend the
	// session without re-attach.
	if payload.is_element() {
		pe := payload.element()
		if pe.name == 'xsp-auth' && el_attr_str(pe, 'phase') == 'present' {
			if c.authz == unsafe { nil } {
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_authority,
					'E_XSP_STORE_AUTHORITY: this listener has no [grants] configured — presentations need the enforcing posture (§6.1)'))
				return
			}
			vpt := xsp_auth_child_text(pe, 'vp') or {
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_authority,
					'E_XSP_STORE_AUTHORITY: phase=present carries no [vp "<canonical text>"] field'))
				return
			}
			vp := sx_parse_vp_text(vpt) or {
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_authority,
					'E_XSP_STORE_AUTHORITY: [vp …] field must carry canonical [vp [vc …]…] text'))
				return
			}
			pres := sx_present_locked(mut srv, mut c, vp)
			if is_err_value(pres) {
				sx_error_bin_locked(mut srv, c.id, stream, pres)
				return
			}
			sx_reply_bin_locked(mut srv, c.id, stream, pres)
			return
		}
	}
	// verbs ride TEXT frames (canonical CX) — the fabric lane ruling
	// generalized (data-bin never carries verb trees).
	if el_attr_str(fe, 'binary') == 'true' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
			'E_XSP_STORE_WIRE: store verbs ride text frames carrying canonical CX (binary=false)'))
		return
	}
	text := arg_string(payload) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
			'E_XSP_STORE_WIRE: text request payload must be a string of canonical CX'))
		return
	}
	// cx-platform-store#60: a docs-put in the client's shape is read with no text parse
	if req := sx_docs_put_request_read(text) {
		sx_dispatch_verb_locked(mut srv, mut c, stream, req)
		return
	}
	// cx-platform-store#175 step 2: a journal-append-all in the client's shape is read with no
	// text parse; the envelope's read is timed either way (the TIME2-PHASES row)
	aa := text.starts_with('[journal-append-all ')
	tp := if aa { time.sys_mono_now() } else { u64(0) }
	if aa {
		if req := sxj_append_all_request_read(text) {
			g_sxj_aa_parse_ns += time.sys_mono_now() - tp
			g_sxj_aa_reads++
			sx_dispatch_verb_locked(mut srv, mut c, stream, req)
			return
		}
	}
	if store_counting {
		sx_request_text_parses++
	}
	parsed := cx.parse(text) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
			'E_XSP_STORE_WIRE: unparseable request payload: ${err.msg()}'))
		return
	}
	if parsed.elements.len == 0 || !parsed.elements[0].is_element() {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
			'E_XSP_STORE_WIRE: request payload must be one verb element'))
		return
	}
	req := parsed.elements[0].element()
	if aa {
		g_sxj_aa_parse_ns += time.sys_mono_now() - tp
		g_sxj_aa_parses++
	}
	sx_dispatch_verb_locked(mut srv, mut c, stream, req)
}

// sx_docs_put_request_read reads a docs-put request in exactly the shape the client writes it
// (xcl_docs_put_verb: `[docs-put`, then ` durability="V"` and ` errs="V"` when set, in that
// order, then ` [d alias="V" [body::bytes 0xX]]` or ` [d [body::bytes 0xX]]` a document, then
// `]` — V with no `"`, `\`, `&` or control character, X a non-empty even run of lowercase hex
// digits) into the element the text parser makes of it, with no parser (cx-platform-store#60:
// the parse of every single write's request was the serve layer's largest share of the
// daemon's garbage, ~9 KB a write-row write, whose collections are the four-writer row's p99).
// The client's reply readers are its twins (xcl_docs_put_result_read, xcl_doc_reply_read). Any
// other text answers none and is parsed as before.
fn sx_docs_put_request_read(txt string) ?cx.Element {
	head := '[docs-put'
	if !txt.starts_with(head) || !txt.ends_with(']') {
		return none
	}
	mut i := head.len
	mut attrs := []cx.Attribute{}
	for an in ['durability', 'errs'] {
		if v, j := sx_dq_attr(txt, i, an) {
			attrs << cx.Attribute{
				name:  an
				value: cx.sv_string(v)
			}
			i = j
		}
	}
	mut items := []cx.Node{}
	for {
		if i >= txt.len {
			return none
		}
		if txt[i] == `]` {
			if i + 1 != txt.len {
				return none
			}
			break
		}
		if !sx_dq_at(txt, i, ' [d') {
			return none
		}
		i += 3
		mut dattrs := []cx.Attribute{}
		if v, j := sx_dq_attr(txt, i, 'alias') {
			dattrs << cx.Attribute{
				name:  'alias'
				value: cx.sv_string(v)
			}
			i = j
		}
		pre := ' [body::bytes 0x'
		if !sx_dq_at(txt, i, pre) {
			return none
		}
		hs := i + pre.len
		mut he := hs
		for he < txt.len && ((txt[he] >= `0` && txt[he] <= `9`) || (txt[he] >= `a` && txt[he] <= `f`)) {
			he++
		}
		if he == hs || (he - hs) % 2 != 0 || !sx_dq_at(txt, he, ']]') {
			return none
		}
		body := cx.mk_element(cx.Element{
			name:  'body'
			items: [cx.mk_scalar(.bytes_type, cx.sv_string(txt[hs - 2..he]))]
			meta:  &cx.ElementMeta{
				data_type: 'bytes'
			}
		})
		items << cx.mk_element(cx.Element{
			name:  'd'
			attrs: dattrs
			items: [body]
		})
		i = he + 2
	}
	return cx.Element{
		name:  'docs-put'
		attrs: attrs
		items: items
	}
}

// sx_dq_at reports whether `lit` is at `txt[i..]`
@[inline]
fn sx_dq_at(txt string, i int, lit string) bool {
	if i + lit.len > txt.len {
		return false
	}
	for k in 0 .. lit.len {
		if txt[i + k] != lit[k] {
			return false
		}
	}
	return true
}

// sx_dq_attr reads ` <name>="V"` at `txt[i..]` (V as sx_docs_put_request_read takes it) and
// answers V and the index past the closing quote
fn sx_dq_attr(txt string, i int, name string) ?(string, int) {
	if i + name.len + 4 > txt.len || txt[i] != ` ` || !sx_dq_at(txt, i + 1, name)
		|| txt[i + 1 + name.len] != `=` || txt[i + 2 + name.len] != `"` {
		return none
	}
	vs := i + 3 + name.len
	mut k := vs
	for k < txt.len && txt[k] != `"` {
		c := txt[k]
		if c < 0x20 || c == `\\` || c == `&` || c == 0x7f {
			return none
		}
		k++
	}
	if k >= txt.len {
		return none
	}
	return txt[vs..k], k + 1
}

// ── attach (XSP-AUTH responder, the fabric shape) ──────────────────────────

// sx_attach_confirm is the store server's RESPONDER HALF of the handshake:
// the Ring-1 XSP-AUTH calculus (`xsp-auth-confirm` — the whole §4 verification:
// transcript, channel binding, key confirmation, the §4.4a computed offer
// intersection, and the `require-mutual` posture) run against the daemon's own
// identity, and nothing else. It returns M4, or the exact `CXER-XSP-AUTH-*`
// refusal value to send verbatim.
//
// RULED: RS-6 (#1591 item 8). This used to be `session_attach_xsp_impl`, which
// ran the same verb and then ESTABLISHED a session — minting a `SessionRecord`
// and writing it to a session store on every attach. The store server never
// read that record back (it re-derives the principal from M1 itself), so the
// only thing the detour bought was the store→session→store cycle that the
// repository split has to remove. Authentication here is now exactly the trust
// primitives: the handshake proves control of the initiator DID, a presented
// `[vp …]` is did/vc-verified (sx_present_locked), and the daemon's own
// `[grants]` document plus the one authz decision answer every verb.
//
// M4's `[session …]` is the CONNECTION's own name — mount plus connection id.
// It rides OUTSIDE the signed transcript (the transcript covers M1/M2), so it
// is a label for the peer's logs, not a token: nothing is stored under it and
// nothing is ever looked up by it.
fn sx_attach_confirm(m1 cx.Node, m2 cx.Node, m3 cx.Node, eph_priv []u8, require_mutual bool, principal string, mount string, conn_id int) cx.Node {
	mut opts := [
		sw_kv('eph-priv', bytes_node(eph_priv)),
	]
	if require_mutual {
		opts << sw_kv('require-mutual', crypto_string_node('true'))
	}
	opts << sw_kv('session', cx.mk_element(cx.Element{
		name:  'session'
		attrs: [mk_attr('id', 'xsp:${mount}:${conn_id}')]
		items: [
			cx.mk_element(cx.Element{
				name:  'principal'
				items: [crypto_string_node(principal)]
			}),
			cx.mk_element(cx.Element{
				name:  'tenant'
				items: [crypto_string_node(mount)]
			}),
		]
	}))
	m4 := xsp_auth_stdlib_builtin('xsp-auth-confirm', [m1, m2, m3, cx.mk_map(opts)]) or {
		return mk_err(sx_err_attach, 'E_XSP_STORE_ATTACH: the xsp-auth confirm verb did not dispatch')
	}
	return m4
}

// sx_challenge — the M2 [xsp-auth challenge]: the ephemeral X25519 key and
// the daemon's signature over the transcript (pure: cfg is read-only here)
fn sx_challenge(cfg XspConfig, msg cx.Element, nonce []u8, eph_priv []u8) ?cx.Node {
	mut sk := eph_priv.clone()
	x25519_clamp(mut sk)
	eph_pub := x25519_scalar_base_mult(sk)
	opts := cx.mk_map([
		sw_kv('did', crypto_string_node(cfg.identity_did)),
		sw_kv('nonce', bytes_node(nonce)),
		sw_kv('eph', bytes_node(eph_pub)),
		sw_kv('key', bytes_node(cfg.identity_seed)),
		// §4.4a: the daemon's semantic token set, offered INSIDE the
		// signed transcript. W4 added store-feed (the §5 change
		// feed) and store-delta (∂ body carriage); W5 adds peer
		// when the daemon designates a revocations journal —
		// growth = a token.
		sw_kv('offer-profiles', crypto_string_node('store')),
		sw_kv('offer-features', crypto_string_node(sx_offer_features(cfg))),
	])
	return xsp_auth_stdlib_builtin('xsp-auth-challenge', [cx.mk_element(msg), opts])
}

// sx_attach_prepare — the handshake's key agreement and signatures, computed
// on the connection's reader BEFORE it takes srv.mu (cx-private#784 M3: each
// phase held the server lock 50–100 ms, and every other session on the
// daemon — the group's own exchanges among them — waited behind it). It
// decides nothing: sx_attach_locked makes every check and refusal as before
// and only takes the precomputed M2/M4 in place of computing them; any
// failure here leaves the lock-held path to compute and report it.
fn sx_attach_prepare(mut srv StoreXspServer, mut c SxConn, fe cx.Element) {
	c.pre_hello = false
	c.pre_prove = false
	if el_attr_str(fe, 'type') != 'request' {
		return
	}
	payload := xsp_payload_value(fe) or { return }
	if !payload.is_element() {
		return
	}
	msg := payload.element()
	match el_attr_str(msg, 'phase') {
		'hello' {
			nonce := crypto_random_octets(32) or { return }
			eph_priv := crypto_random_octets(32) or { return }
			cfg, _ := sx_hs_snapshot(mut srv) // off srv.mu (cx-platform-store#139)
			m2 := sx_challenge(cfg, msg, nonce, eph_priv) or { return }
			if is_err_value(m2) || !m2.is_element() {
				return
			}
			c.pre_m2 = m2.element()
			c.pre_eph = eph_priv
			c.pre_hello = true
		}
		'prove' {
			if !c.has_pend {
				return
			}
			mut mount_name := xsp_m3_tenant(msg)
			// off srv.mu (cx-platform-store#139): the mounts are fixed at the daemon's start,
			// the config is the handshake's snapshot
			cfg, _ := sx_hs_snapshot(mut srv)
			nmounts := srv.ctx.mounts.len
			if mount_name == '' && nmounts == 1 {
				mount_name = srv.ctx.mounts.keys()[0]
			}
			known := mount_name in srv.ctx.mounts
			mutual_req := cfg.mutual
			floor := cfg.floor
			if !known {
				return
			}
			mut principal := xsp_auth_child_text(c.pend_m1, 'initiator') or { '' }
			if principal == '' {
				principal = floor
			}
			m4 := sx_attach_confirm(cx.mk_element(c.pend_m1), cx.mk_element(c.pend_m2),
				cx.mk_element(msg), c.pend_eph_priv, mutual_req, principal, mount_name, c.id)
			if is_err_value(m4) || !m4.is_element() {
				return
			}
			c.pre_m4 = m4.element()
			c.pre_prove = true
		}
		else {}
	}
}

// sx_attach_offlock answers a handshake frame without srv.mu (cx-platform-store#139, DESIGN-139b
// cause A: behind the slow clients' 4,000-document turns, which hold srv.mu whole, the hello's and
// the prove's turns waited past the client's 5,000 ms handshake budget — 'xsp attach: no M2' /
// 'no M4'). It only ACCEPTS: M2 for a hello sx_attach_prepare computed, M4 for a prove it
// computed whose attach carries no presentation and passes every check on the handshake's config
// snapshot. Anything else answers false and takes the locked path, which makes every refusal
// exactly as before.
fn sx_attach_offlock(mut srv StoreXspServer, mut c SxConn, fe cx.Element) bool {
	if el_attr_str(fe, 'type') != 'request' {
		return false
	}
	stream := el_attr_str(fe, 'stream').i64()
	payload := xsp_payload_value(fe) or { return false }
	if !payload.is_element() {
		return false
	}
	msg := payload.element()
	match el_attr_str(msg, 'phase') {
		'hello' {
			if !c.pre_hello {
				return false
			}
			b := sx_frame_bin('reply', stream, cx.mk_element(c.pre_m2)) or { return false }
			sx_out_push(mut c, b) or { return false }
			c.pre_hello = false
			c.has_pend = true
			c.pend_m1 = msg
			c.pend_m2 = c.pre_m2
			c.pend_eph_priv = c.pre_eph
			return true
		}
		'prove' {
			return sx_prove_offlock(mut srv, mut c, stream, msg)
		}
		else {
			return false
		}
	}
}

// sx_prove_offlock — the prove turn of sx_attach_locked for an attach with no [vp], decided on the
// handshake's config snapshot: M4 goes out at once, then the session enters srv.conns under
// srv.mu (waiting there behind a long turn is the session's first locked act, as its [session]
// read is). A reload folded between the snapshot and that commit re-seats the session's config
// roots on the folded config, as sx_refold_grants_locked does for every live session; a principal
// the folded grants can no longer bind to a class is closed.
fn sx_prove_offlock(mut srv StoreXspServer, mut c SxConn, stream i64, msg cx.Element) bool {
	if !c.pre_prove || !c.has_pend || sx_m3_vp_present(msg) {
		return false
	}
	if _ := sx_m3_vp_text(msg) {
		return false
	}
	cfg, gen := sx_hs_snapshot(mut srv)
	mut mount_name := xsp_m3_tenant(msg)
	if mount_name == '' {
		if srv.ctx.mounts.len != 1 {
			return false
		}
		mount_name = srv.ctx.mounts.keys()[0]
	}
	local := srv.ctx.mounts[mount_name] or { return false }
	mut principal := xsp_auth_child_text(c.pend_m1, 'initiator') or { '' }
	mutual := principal != ''
	if principal == '' {
		principal = cfg.floor
	}
	m4 := c.pre_m4
	confirmed_profiles := xsp_auth_child_text(m4, 'confirmed-profiles') or { '' }
	confirmed_features := xsp_auth_child_text(m4, 'confirmed-features') or { '' }
	if !confirmed_profiles.split(' ').contains('store') {
		return false
	}
	vis_class := vis_bind_class(cfg.grants, principal, local) or { return false }
	b := sx_frame_bin('reply', stream, cx.mk_element(m4)) or { return false }
	sx_out_push(mut c, b) or { return false }
	c.pre_prove = false
	c.has_pend = false
	c.established = true
	c.vis_class = vis_class
	c.principal = principal
	c.mutual = mutual
	c.mount = mount_name
	c.confirmed_profiles = confirmed_profiles
	c.confirmed_features = confirmed_features
	c.hs_gen = gen
	if cfg.grants.len > 0 {
		sx_seat_config_roots(mut c, cfg)
	}
	c.handle.read_deadline_ms = xsp_idle_tick_ms // M4 exchanged (RULED: 1317-h)
	stdatomic.store_u64(&c.holding, 1)
	srv.mu.lock()
	sx_refold_grants_locked(mut srv)
	mut keep := true
	if srv.grants_gen != c.hs_gen {
		if c.authz != unsafe { nil } || srv.cfg.grants.len > 0 {
			sx_seat_config_roots(mut c, srv.cfg)
		}
		if cls := vis_bind_class(srv.cfg.grants, principal, local) {
			c.vis_class = cls
		} else {
			keep = false
		}
		c.hs_gen = srv.grants_gen
	}
	if keep {
		sx_conn_register_locked(mut srv, mut c)
		c.last_seen = sx_now_ms()
	} else {
		sx_close_c_locked(mut srv, mut c)
	}
	srv.mu.unlock()
	if keep {
		// §7a.1: the signed, generation-bound profile advert, as after a locked M4
		spawn sx_send_advert(mut srv, c.id, c.mount, true)
	}
	return true
}

fn sx_attach_locked(mut srv StoreXspServer, mut c SxConn, stream i64, payload cx.Node) {
	if !payload.is_element() {
		sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_attach,
			'E_XSP_STORE_ATTACH: attach expects [xsp-auth …] payloads before any verb'))
		return
	}
	msg := payload.element()
	phase := el_attr_str(msg, 'phase')
	match phase {
		'hello' {
			if c.pre_hello {
				// computed off the lock by sx_attach_prepare for this frame
				c.pre_hello = false
				c.has_pend = true
				c.pend_m1 = msg
				c.pend_m2 = c.pre_m2
				c.pend_eph_priv = c.pre_eph
				sx_reply_bin_locked(mut srv, c.id, stream, cx.mk_element(c.pre_m2))
				return
			}
			nonce := crypto_random_octets(32) or {
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_attach,
					'E_XSP_STORE_ATTACH: entropy unavailable'))
				return
			}
			eph_priv := crypto_random_octets(32) or {
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_attach,
					'E_XSP_STORE_ATTACH: entropy unavailable'))
				return
			}
			m2 := sx_challenge(srv.cfg, msg, nonce, eph_priv) or {
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_attach,
					'E_XSP_STORE_ATTACH: challenge failed'))
				return
			}
			if is_err_value(m2) {
				sx_error_bin_locked(mut srv, c.id, stream, m2)
				return
			}
			c.has_pend = true
			c.pend_m1 = msg
			c.pend_m2 = m2.element()
			c.pend_eph_priv = eph_priv
			sx_reply_bin_locked(mut srv, c.id, stream, m2)
		}
		'prove' {
			use_pre := c.pre_prove
			c.pre_prove = false
			if !c.has_pend {
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_attach,
					'E_XSP_STORE_ATTACH: prove without a pending hello on this connection'))
				return
			}
			m1 := c.pend_m1
			m2 := c.pend_m2
			eph_priv := c.pend_eph_priv
			c.has_pend = false
			// mount routing: M3 [attach [tenant "<store-name>"]]; absent = the
			// sole mount (the store HTTP plane sole-store shorthand); ambiguous or unknown
			// is a loud refusal.
			mut mount_name := xsp_m3_tenant(msg)
			if mount_name == '' {
				if srv.ctx.mounts.len == 1 {
					mount_name = srv.ctx.mounts.keys()[0]
				} else {
					sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_mount,
						'E_XSP_STORE_MOUNT: M3 [attach] names no [tenant …] and the daemon mounts ${srv.ctx.mounts.len} stores'))
					return
				}
			}
			if mount_name !in srv.ctx.mounts {
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_mount,
					'E_XSP_STORE_MOUNT: no store mounted as "${mount_name}"'))
				return
			}
			// RS-6: the session PRINCIPAL is the proven initiator DID (or the
			// configured anonymous floor) — read straight off the
			// transcript-signed M1, never looked up in a session table.
			mut principal := xsp_auth_child_text(m1, 'initiator') or { '' }
			mutual := principal != ''
			if principal == '' {
				principal = srv.cfg.floor
			}
			m4 := if use_pre {
				cx.mk_element(c.pre_m4)
			} else {
				sx_attach_confirm(cx.mk_element(m1), cx.mk_element(m2), cx.mk_element(msg),
					eph_priv, srv.cfg.mutual, principal, mount_name, c.id)
			}
			if is_err_value(m4) {
				// the exact CXER-XSP-AUTH-* refusal, verbatim — fail-closed.
				sx_error_bin_locked(mut srv, c.id, stream, m4)
				return
			}
			mut confirmed_profiles := ''
			mut confirmed_features := ''
			if m4.is_element() {
				confirmed_profiles = xsp_auth_child_text(m4.element(), 'confirmed-profiles') or { '' }
				confirmed_features = xsp_auth_child_text(m4.element(), 'confirmed-features') or { '' }
			}
			// §4.4a: the confirmed intersection is the vocabulary. A peer that
			// did not offer `store` has nothing to say on this listener —
			// refused loudly at attach, never a half-attached session.
			if !confirmed_profiles.split(' ').contains('store') {
				peer_offer := xsp_auth_child_text(m1, 'offer-profiles') or { '' }
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_attach,
					'E_XSP_STORE_ATTACH: no common profile — this listener serves "store", the peer offered "${peer_offer}"'))
				return
			}
			// store.md §6.7 slice 2 (#1939): bind the principal to ONE class
			// of the mount's lattice (its grant's vis=, else the bottom
			// class) — a binding that cannot be made refuses the attach.
			vis_class := vis_bind_class(srv.cfg.grants, principal, srv.ctx.mounts[mount_name] or {
				vis_empty_node()
			}) or {
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(vis_err_class, err.msg()))
				return
			}
			c.established = true
			c.vis_class = vis_class
			c.principal = principal
			c.mutual = mutual
			c.mount = mount_name
			c.confirmed_profiles = confirmed_profiles
			c.confirmed_features = confirmed_features
			// W4 §6.1: with [grants …] configured the session carries a
			// VC-compilable authority basis and every verb is PEP-checked.
			if srv.cfg.grants.len > 0 {
				// #986: seated through the ONE re-fold entry point, so the
				// config-root id set is recorded and a later reload
				// replaces exactly these records.
				sx_seat_config_roots(mut c, srv.cfg)
			}
			// an M3 [attach [vp "<canonical text>"]] presentation compiles
			// BEFORE the attach completes — a bad credential fails the attach
			// loudly, never a half-authorized session (identity model §5.1;
			// the single-scalar text carriage is the §4.4a shape rule + the
			// L165 lossless-lane rule, see sx_m3_vp_text).
			if vpt := sx_m3_vp_text(msg) {
				if c.authz == unsafe { nil } {
					c.established = false
					sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_authority,
						'E_XSP_STORE_AUTHORITY: this listener has no [grants] configured — presentations need the enforcing posture (§6.1)'))
					return
				}
				vp := sx_parse_vp_text(vpt) or {
					c.established = false
					c.authz = unsafe { nil }
					sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_authority,
						'E_XSP_STORE_AUTHORITY: [vp …] field must carry canonical [vp [vc …]…] text'))
					return
				}
				pres := sx_present_locked(mut srv, mut c, vp)
				if is_err_value(pres) {
					c.established = false
					c.authz = unsafe { nil }
					sx_error_bin_locked(mut srv, c.id, stream, pres)
					return
				}
			} else if sx_m3_vp_present(msg) {
				// R3.1 / audit F-20: a [vp] field IS present but not in the
				// single-scalar canonical-text carriage (e.g. the nested
				// [vp [vc …]] element). Refuse the attach LOUDLY — the spec'd
				// CXER5021 — never a quietly under-authorized session with
				// zero compiled authority and opaque per-verb denies.
				c.established = false
				c.authz = unsafe { nil }
				sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_authority,
					'E_XSP_STORE_AUTHORITY: [vp] must be the single-scalar canonical-text carriage ([vp "<canonical [vp [vc …]…] text>"]) — a nested element does not survive the signed-transcript/data-bin lanes (§6.1, §4.4a shape rule)'))
				return
			}
			c.handle.read_deadline_ms = xsp_idle_tick_ms // M4 exchanged (RULED: 1317-h)
			sx_reply_bin_locked(mut srv, c.id, stream, m4)
			// §7a.1: the M4-confirmed attach is followed by the signed,
			// generation-bound profile advert (ONE stream-0 event), signed
			// by the reader once it has let go of srv.mu (sx_send_advert)
			c.advert_due = true
		}
		else {
			sx_error_bin_locked(mut srv, c.id, stream, mk_err(sx_err_attach,
				'E_XSP_STORE_ATTACH: expects phase=hello or phase=prove (got "${phase}")'))
		}
	}
}

// ── envelope field readers ─────────────────────────────────────────────────

// sx_hex_image decodes a `::bytes` field's canonical text image (`0x<hex>`,
// lowercase). Only the canonical spelling is accepted — validators refuse,
// builders normalize (the W2 canonicality posture).
fn sx_hex_image(img string) ?[]u8 {
	if !img.starts_with('0x') {
		return none
	}
	// decoded in place from the image (cx-platform-store#61): no slice past the `0x` and no
	// .bytes() copy of it before the octets — the body once. It answers what
	// encoding.hex.decode(img[2..]) answered: a second `0x`/`0X` skipped, an odd digit count
	// read as if a `0` led it, either case of a-f, none on any other character.
	mut i := 2
	if img.len >= 4 && img[2] == `0` && (img[3] == `x` || img[3] == `X`) {
		i = 4
	}
	n := img.len - i
	mut out := []u8{len: (n + 1) >> 1}
	mut o := 0
	if n & 1 == 1 {
		out[0] = sx_hex_nibble(img[i]) or { return none }
		i++
		o = 1
	}
	for i < img.len {
		hi := sx_hex_nibble(img[i]) or { return none }
		lo := sx_hex_nibble(img[i + 1]) or { return none }
		out[o] = (hi << 4) | lo
		o++
		i += 2
	}
	return out
}

@[inline]
fn sx_hex_nibble(c u8) ?u8 {
	return match c {
		`0`...`9` { c - `0` }
		`a`...`f` { c - `a` + 10 }
		`A`...`F` { c - `A` + 10 }
		else { none }
	}
}

// sx_bytes_child reads a `[<name>::bytes 0x…]` child's octets.
fn sx_bytes_child(e cx.Element, name string) ?[]u8 {
	for it in e.items {
		if it.is_element() && it.element().name == name {
			for ch in it.element().items {
				if ch.is_scalar_node() {
					return sx_hex_image(cx.scalar_value_str_public(ch.scalar_node().value))
				}
			}
		}
	}
	return none
}

// sx_mh_attr reads a varint-multihash `<name>::bytes=0x…` attribute and
// returns (multihash bytes, algo name, digest). Fail-closed on an
// unregistered code or a digest-length mismatch (the crypto-agility
// bijection's refusal rules).
fn sx_mh_attr(e cx.Element, name string) ?([]u8, string, []u8) {
	img := sw_attr(e, name)
	if img == '' {
		return none
	}
	mh := sx_hex_image(img) or { return none }
	algo, digest := cx.cx_multihash_decode(mh) or { return none }
	return mh, algo, digest
}

// ── verbs ──────────────────────────────────────────────────────────────────

fn sx_dispatch_verb_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	local := srv.ctx.mounts[c.mount] or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_mount,
			'E_XSP_STORE_MOUNT: mount "${c.mount}" is gone'))
		return
	}
	// W4 §6.1: under the enforcing posture EVERY KNOWN verb is decided by the
	// ONE decision function over the session's authority basis; the [deny …]
	// value rides the wire VERBATIM (CXER4700-band as data; budget
	// exhaustion carries CXER4713 + [retry-after …]). An UNKNOWN verb is not
	// in sx_verbs, so it never enters this PEP block at all — it falls through
	// to the refuse-by-name path below (CXER5012). (Corrected R3.5: the PEP
	// does NOT map unknown verbs to `admin`; they are gated purely by name.)
	if c.authz != unsafe { nil } && req.name in sx_verbs {
		// §4.4: the document pushdown family reads the same slice its path=
		// names, so the PEP judges it there exactly as it judges `query`.
		slice := if req.name in ['query', 'query-fold', 'query-map', 'doc-query'] {
			req.attr('path')
		} else {
			''
		}
		// W5 §7.1: a revocations-plane feed is the `peer` class (narrower
		// than read — a peer daemon receives revocations without holding
		// read on the data planes); everything else maps by verb.
		mut cap := sx_verb_capability(req.name)
		if req.name == 'feed' && sx_feed_names_revocations(req) {
			cap = 'peer'
		}
		dec := sx_pep_decide(mut c, cap, slice, srv.revoked)
		mut permitted := false
		if dec.is_element() && dec.element().name == 'permit' {
			permitted = true
		}
		if !permitted {
			sx_error_locked(mut srv, c.id, stream, dec)
			return
		}
	}
	// cx-private#784 S2 (§5.2 Reads): a journal read naming a group waits
	// for the group's read rule first, off the server's lock
	if req.has_attr('group') && req.name in grp_read_verbs {
		if grp_read_gate_locked(mut srv, mut c, stream, req) {
			return
		}
	}
	// §5.5 (cx-platform-store#45): a group's doc-query is read at its
	// leaseholder after the read-at-T barrier, its rows read off the lock
	if req.name == 'doc-query' {
		if grp_doc_query_gate_locked(mut srv, mut c, stream, req) {
			return
		}
	}
	// Serialize store ops on the mount's op lock, exactly as the store HTTP route
	// does (the daemon has many connections on one handle and must SERIALIZE;
	// store_stdlib_builtin_inner bypasses the eval-path try_lock guard).
	// cx-private#784 M3: the group's own verbs read no store state on this
	// path (the consensus step; the leaseholder's propose, which the group
	// host applies under the store lock on its own thread; the voter change),
	// so they do not wait for the store lock while srv.mu is held — a
	// group-step queued behind an apply's flush held every session on the
	// daemon, the group's election messages among them, for 50–150 ms
	// cx-platform-store#18 T-2 / #17: an object-graph write (objects-put,
	// refs-set) runs on a thread of its own, the server's lock free, and
	// commits through the store's group commit (sx_graph_group): staged under
	// the store's lock, flushed after it is released — every other session (a
	// group's appends and consensus among them) goes on during its flush; the
	// answer and the feeds' wake-up follow under the server's lock
	if req.name in ['objects-put', 'refs-set'] && c.vis_class == '' {
		if _ := store_for_guard(local) {
			conn_id := c.id
			sx_conn_graph_begin(mut c)
			spawn sx_graph_write(mut srv, conn_id, stream, req, local)
			return
		}
	}
	if req.name in ['group-step', 'group-change', 'group-transfer', 'group-ingest', 'group-freeze',
		'group-thaw', 'group-rids', 'group-image-now', 'group-image-part', 'group-erase', 'group-shred-status']
		|| req.name in grp_txn_verbs
		|| (req.name == 'journal-append' && c.vis_class == '') {
		match req.name {
			'group-step' { sx_group_step_locked(mut srv, mut c, stream, req) }
			'group-change' { sx_group_change_locked(mut srv, mut c, stream, req) }
			'group-transfer' { sx_group_transfer_locked(mut srv, mut c, stream, req) }
			'group-ingest', 'group-freeze', 'group-thaw' { sx_group_move_locked(mut srv, mut c, stream, req) }
			'group-rids' { sx_group_rids_locked(mut srv, mut c, stream, req) }
			'group-image-now' { sx_group_image_now_locked(mut srv, mut c, stream, req) }
			'group-image-part' { sx_group_image_part_locked(mut srv, mut c, stream, req) }
			'group-erase' { sx_group_erase_locked(mut srv, mut c, stream, req) }
			'group-shred-status' { sx_group_shred_status_locked(mut srv, mut c, stream, req) }
			'journal-append' { sx_journal_append_locked(mut srv, mut c, stream, req) }
			else { sx_txn_locked(mut srv, mut c, stream, req) }
		}
		return
	}
	mut guard := store_for_guard(local) or { unsafe { nil } }
	if guard != unsafe { nil } {
		store_lock_enter(mut guard)
	}
	defer {
		if guard != unsafe { nil } {
			store_lock_exit(mut guard)
		}
	}
	// store.md §6.7 slice 2 (#1939): a session bound below the top class is
	// served its class corpus, or refused — never the true corpus.
	if c.vis_class != '' && guard != unsafe { nil } {
		vcls := sx_vis_gate(c.vis_class, guard, req) or {
			sx_error_locked(mut srv, c.id, stream, sx_vis_refusal(err.msg()))
			return
		}
		if vcls != '' {
			match req.name {
				'get' {
					hash := req.attr('hash')
					if hash == '' {
						sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
							'E_XSP_STORE_WIRE: get needs hash='))
						return
					}
					sx_reply_locked(mut srv, c.id, stream, sx_vis_get(guard, local, vcls,
						hash))
					return
				}
				'query', 'list', 'iter' {
					sx_stream_start_locked(mut srv, mut c, stream, sx_vis_with_class(req, vcls),
						local)
					return
				}
				'aliases' {
					sx_vis_aliases_locked(mut srv, mut c, stream, sx_vis_with_class(req, vcls),
						local)
					return
				}
				'refs' {
					sx_vis_refs_locked(mut srv, mut c, stream, req, local, mut guard, vcls)
					return
				}
				'objects-have', 'objects-get' {
					sx_vis_objects_locked(mut srv, mut c, stream, req, mut guard, vcls)
					return
				}
				'log' {
					sx_vis_log_locked(mut srv, mut c, stream, local, mut guard, vcls)
					return
				}
				else {}
			}
		}
	}
	match req.name {
		'capabilities' {
			backend, readf, writef, listf := svc_mount_caps(local)
			// §7a.1/§4.1: capabilities RESTATES the advert's `generation=` —
			// the ATTR form, matching the advert's own spelling (F-30/R3.14
			// cutover: the former [generation N] child element is gone; two
			// surfaces, one truth, ONE shape) — plus the [guarantees …] set.
			mut sb := '[capabilities generation=${sx_advert_generation(mut srv)} [profile "store"] [profile-version "1"] [server-impl "cx-store-serve"]'
			sb += ' [store name="${c.mount}" backend="${backend}" read=${readf} write=${writef} list=${listf}]'
			sb += ' [ops'
			for v in sx_verbs {
				sb += ' "${v}"'
			}
			sb += '] [features "${sx_offer_features(srv.cfg)}"] [guarantees "${sx_guarantees}"]]'
			sx_reply_locked(mut srv, c.id, stream, sb)
		}
		'get' {
			mut hash := req.attr('hash')
			if hash == '' && req.attr('alias') != '' {
				// store.md §6.2 get-alias-doc (cx-platform-store#61): the alias
				// resolved here, so a keyed read is one round trip; a miss is
				// absence as DATA ([doc alias= present=false]), never an error
				name := req.attr('alias')
				if e := svc_lane_refusal(local, name) {
					// cx-platform-store#188: a laned stream's aliases do not name its entries
					sx_error_locked(mut srv, c.id, stream, e)
					return
				}
				ar := store_stdlib_builtin_inner('store-get-alias', [local, store_str(name)]) or {
					sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
						'E_XSP_STORE_INTERNAL: get alias= failed'))
					return
				}
				if is_err_value(ar) {
					sx_error_locked(mut srv, c.id, stream, ar)
					return
				}
				if !ar.is_scalar_node() {
					sx_reply_locked(mut srv, c.id, stream, '[doc alias="${sw_msg_esc(name)}" present=false]')
					return
				}
				hash = sw_scalar(ar)
			}
			if hash == '' {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
					'E_XSP_STORE_WIRE: get needs hash= or alias='))
				return
			}
			cx.cx_parse_tagged_address(hash) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_address,
					'E_XSP_STORE_ADDRESS: ${err.msg()}'))
				return
			}
			// §7b: a lawfully erased doc answers the typed tombstone VERBATIM.
			// Checked BEFORE the doc read: since #720 the local get-doc-text
			// ALSO answers the tombstone (as present text) — reaching the
			// present branch would wrap the tombstone as an ordinary
			// [doc present=true …] body, breaking the wire shape.
			if guard != unsafe { nil } {
				if tomb := guard.erased[hash] {
					sx_reply_locked(mut srv, c.id, stream, tomb)
					return
				}
			}
			// cx-platform-store#61: a point read is one read entry — the pages it faults in of
			// the mapped packs and refs levels are released at the close of a bulk reader
			sx_conn_read_mark(mut c, 1)
			r := store_stdlib_builtin_inner('store-get-doc-text', [local, store_str(hash)]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: get failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r)
				return
			}
			if r.is_scalar_node() {
				text := cx.scalar_value_str_public(r.scalar_node().value)
				doc := cx.parse(text) or {
					sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
						'E_XSP_STORE_INTERNAL: stored doc unparseable'))
					return
				}
				// §7b via a PROXIED substrate: when the mount's own read
				// answers the tombstone as text (a cx-store:// inner hop, or
				// the #720 local read), pass it through VERBATIM — never
				// wrapped as a present doc body. Unambiguous: a tombstone's
				// hash= names the REQUESTED address, while a genuine stored
				// [erased …] document's own address is the hash of its text
				// (attr==address would be a hash fixpoint).
				if doc.elements.len > 0 {
					root := doc.elements[0]
					if root.is_element() {
						if root.element().name == 'erased' && root.element().attr('hash') == hash {
							sx_reply_locked(mut srv, c.id, stream, text)
							return
						}
					}
				}
				bin := cx.emit_ast_bin(doc)
				sx_reply_locked(mut srv, c.id, stream, '[doc hash="${hash}" present=true [body::bytes 0x${bin.hex()}]]')
				return
			}
			// (the erased answer moved ABOVE the doc read — see the §7b note
			// at the top of this arm; #720 made the local read tombstone-aware.)
			// absence is DATA, never an error frame (§4.1)
			sx_reply_locked(mut srv, c.id, stream, '[doc hash="${hash}" present=false]')
		}
		'put-blob' {
			// S6/F1': the OPAQUE-document write — raw bytes, byte-exact,
			// identity = hash of the bytes as given (store.md §4).
			raw := sx_bytes_child(req, 'bytes') or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
					'E_XSP_STORE_BODY: put-blob needs a [bytes::bytes 0x…] child (the raw bytes)'))
				return
			}
			r := store_stdlib_builtin_inner('store-put-blob', [local, store_str(raw.bytestr())]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: put-blob failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r)
				return
			}
			sx_reply_locked(mut srv, c.id, stream, '[put-blob-result key="${sw_scalar(r)}" stored=true]')
		}
		'get-blob' {
			key := req.attr('key')
			if key == '' {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
					'E_XSP_STORE_WIRE: get-blob needs key='))
				return
			}
			cx.cx_parse_tagged_address(key) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_address,
					'E_XSP_STORE_ADDRESS: ${err.msg()}'))
				return
			}
			r := store_stdlib_builtin_inner('store-get-blob', [local, store_str(key)]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: get-blob failed'))
				return
			}
			if is_err_value(r) {
				// F1' absence contract crosses VERBATIM (CXER1121; unlike
				// get's absence-is-data — each surface keeps its own contract)
				sx_error_locked(mut srv, c.id, stream, r)
				return
			}
			sx_reply_locked(mut srv, c.id, stream, '[blob key="${key}" [bytes::bytes 0x${sw_scalar(r).bytes().hex()}]]')
		}
		'put' {
			body := sx_bytes_child(req, 'body') or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
					'E_XSP_STORE_BODY: put needs a [body::bytes 0x…] child (framed ast_bin)'))
				return
			}
			doc := cx.bin_to_doc(body) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
					'E_XSP_STORE_BODY: ast_bin decode failed: ${err.msg()}'))
				return
			}
			mut parts := []string{}
			for el in doc.elements {
				parts << render_canonical(el)
			}
			text := parts.join('\n')
			// content-dedup signal, computed atomically under the op lock
			// (the #190 store HTTP semantics, kept op-for-op for the parity gate).
			canonical := cx.cx_text_canonical(text) or { '' }
			mut existed := false
			if canonical != '' {
				if h := cx.cx_text_hash(canonical) {
					ex := store_stdlib_builtin_inner('store-exists', [local, store_str(h)]) or {
						store_bool(false)
					}
					existed = sw_scalar(ex) == 'true'
				}
			}
			r := store_stdlib_builtin_inner('store-put-doc-text', [local, store_str(text)]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: put failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r)
				return
			}
			stored := if existed { 'false' } else { 'true' }
			sx_reply_locked(mut srv, c.id, stream, '[put-result hash="${sw_scalar(r)}" stored=${stored}]')
		}
		'delete' {
			hash := req.attr('hash')
			if hash == '' {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
					'E_XSP_STORE_WIRE: delete needs hash='))
				return
			}
			// cx-platform-store#179: on a mount a replication group serves, the delete goes
			// through each data group's log so every voter erases (store_group_delete.v)
			if srv.groups != unsafe { nil } {
				mut gsd := srv.groups
				dgroups := gsd.mount_data_groups(c.mount)
				if dgroups.len > 0 {
					sx_group_delete_locked(mut srv, mut c, stream, hash, dgroups, local,
						guard)
					return
				}
			}
			r := store_stdlib_builtin_inner('store-delete-doc', [local, store_str(hash)]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: delete failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r)
				return
			}
			sx_reply_locked(mut srv, c.id, stream, '[delete-result hash="${hash}" deleted=${sw_scalar(r)}]')
		}
		'erase' {
			// §7b.1: the doc-level lawful shred — destroys the doc entry AND
			// records the attributed [erased …] tombstone in one act. The
			// actor is ALWAYS the session principal (server-asserted).
			// Idempotent: re-erasing answers deduped=true; erasing an absent
			// doc still records the tombstone (replica convergence).
			hash := req.attr('hash')
			if hash == '' {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
					'E_XSP_STORE_WIRE: erase needs hash='))
				return
			}
			cx.cx_parse_tagged_address(hash) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_address,
					'E_XSP_STORE_ADDRESS: ${err.msg()}'))
				return
			}
			if guard == unsafe { nil } {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: this mount keeps no local substrate — remote mounts erase at their origin'))
				return
			}
			if guard.read_only {
				sx_error_locked(mut srv, c.id, stream, mk_err('cx-err:CXER1110',
					'E_STORE_READ_ONLY: ${guard.url}'))
				return
			}
			mut root := []u8{}
			if r := store_root(guard, hash) {
				root = r.clone()
			}
			mut request := req.attr('request')
			if request == '' {
				rb := crypto_random_octets(8) or { []u8{} }
				request = 'shred-${rb.hex()}'
			}
			tomb := store_erase_tombstone(hash, root, time.utc().format_rfc3339(),
				c.principal, req.attr('authority'), request)
			// cx-platform-store#182: on a mount a replication group serves, the erase goes
			// through each data group's log so every voter records it (store_group_delete.v)
			if srv.groups != unsafe { nil } {
				mut gse := srv.groups
				egroups := gse.mount_data_groups(c.mount)
				if egroups.len > 0 {
					sx_group_erase_doc_locked(mut srv, mut c, stream, hash, tomb, egroups,
						local, guard)
					return
				}
			}
			// cx-platform-store#184 bar 3: a laned payload is no document — its frames are
			// erased as a voter's apply erases them (apply_payload_erase), the ones appended
			// again after an earlier erase as well (the tombstone already recorded is no dedup
			// while a frame past it lives)
			esid := store_handle_of(local) or { -1 }
			mut laned := false
			if esid >= 0 && jrun_erase_err(esid) == ''
				&& jrun_holds_unerased(esid, hash, jrun_erase_floor(esid, hash)) {
				laned = jrun_erase_payload(esid, hash) or {
					sx_error_locked(mut srv, c.id, stream, store_persist_err(guard, err.msg()))
					return
				}
			}
			// the documents mode: the address's erasure count up and durable before the
			// document goes, under the op lock as delete-doc's (an append of the same content
			// after the erase lives; the entries before it stay erased)
			store_lock_enter(mut guard)
			jsid, jbefore := jrun_docs_erase_doc(guard, esid, hash) or {
				store_lock_exit(mut guard)
				sx_error_locked(mut srv, c.id, stream, store_persist_err(guard, err.msg()))
				return
			}
			landed := store_erase_doc_local(mut guard, hash, tomb)
			if !landed {
				if jsid >= 0 {
					jrun_docs_erase_undo(jsid, hash, jbefore)
				}
				store_lock_exit(mut guard)
				if laned {
					sx_reply_locked(mut srv, c.id, stream, '[erase-result hash="${hash}" erased=true]')
				} else {
					sx_reply_locked(mut srv, c.id, stream, '[erase-result hash="${hash}" erased=false deduped=true]')
				}
				return
			}
			// durability: the removal's T record + the tombstone's E record
			// land in ONE append (file:// replays both; the object-graph
			// backends flush the same state as their manifest delta).
			store_append(mut guard, store_tombstone_record(hash) +
				store_erase_record(hash, tomb)) or {
				if jsid >= 0 {
					jrun_docs_erase_undo(jsid, hash, jbefore)
				}
				store_lock_exit(mut guard)
				sx_error_locked(mut srv, c.id, stream, store_persist_err(guard, err.msg()))
				return
			}
			store_lock_exit(mut guard)
			// §5.0 shape: [erase-result hash= erased= deduped=?] — the request
			// attribution rides the TOMBSTONE and the §5.3 feed act, never this
			// reply (F-30/R3.14: the extra request= attr conformed away).
			sx_reply_locked(mut srv, c.id, stream, '[erase-result hash="${hash}" erased=true]')
		}
		'modify' {
			hash := req.attr('hash')
			mut action := cx.mk_element(cx.Element{
				name: ''
			})
			mut has_action := false
			for it in req.items {
				if it.is_element() && it.element().name == 'action' && it.element().items.len > 0 {
					action = it.element().items[0]
					has_action = true
				}
			}
			if hash == '' || !has_action {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
					'E_XSP_STORE_WIRE: modify needs hash= and an [action <element>] child'))
				return
			}
			r := store_stdlib_builtin_inner('store-modify-doc', [local, store_str(hash), action]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: modify failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r) // CXER1121 etc., verbatim
				return
			}
			sx_reply_locked(mut srv, c.id, stream, '[modify-result old-hash="${hash}" new-hash="${sw_scalar(r)}" stored=true]')
		}
		'list', 'iter', 'query', 'journal-slice', 'journal-since', 'journal-query', 'query-map',
		'doc-query' {
			sx_stream_start_locked(mut srv, mut c, stream, req, local)
		}
		'ft-search' {
			// store.md §6.9: the stored full-text index, searched on the daemon
			sx_ft_search_locked(mut srv, mut c, stream, req, local)
		}
		'facets' {
			// store.md §6.5b: facets counted on the daemon, from its indexes
			sx_facets_locked(mut srv, mut c, stream, req, local)
		}
		'query-count' {
			// store.md §6.5c: a query's rows counted on the daemon
			sx_query_count_locked(mut srv, mut c, stream, req, local)
		}
		'graph' {
			// store.md §6.10: the graph verbs, on the daemon's triple index
			sx_graph_locked(mut srv, mut c, stream, req, local)
		}
		'query-fold' {
			// §4.4: the document pushdown family's request→reply verb
			sxc_fold_verb(mut srv, mut c, stream, req, local)
		}
		'journal-read', 'journal-head', 'journal-verify', 'journal-verify-slice', 'journal-snapshot-verify',
		'journal-fold', 'journal-fold-slice', 'journal-replay', 'journal-dry-run' {
			// S6 §4.3: the journal pushdown family's request→reply verbs
			sxj_reply_verb(mut srv, mut c, stream, req, local)
		}
		'feed' {
			sx_feed_start_locked(mut srv, mut c, stream, req, local)
		}
		'journal-append-all' {
			// cx-platform-store#175 §4.3: an append-all's page as one request, run here
			sxj_append_all_locked(mut srv, mut c, stream, req, local)
		}
		'journal-append' {
			// cx-private#784 S2: the replication group's append, at its leaseholder
			sx_journal_append_locked(mut srv, mut c, stream, req)
		}
		'group-step' {
			// cx-private#784 S2: consensus messages between voter daemons
			sx_group_step_locked(mut srv, mut c, stream, req)
		}
		'group-change' {
			// cx-private#784 S2: a change of the group's voters, at its leaseholder
			sx_group_change_locked(mut srv, mut c, stream, req)
		}
		'group-transfer' {
			// cx-platform-store#18 window 6: the lease moved to another voter
			sx_group_transfer_locked(mut srv, mut c, stream, req)
		}
		'group-status' {
			// cx-platform-store#18 window 10: a group's members, size and rates here
			sx_group_status_locked(mut srv, mut c, stream, req)
		}
		'objects-have', 'objects-get', 'objects-put' {
			if guard == unsafe { nil } {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: no object graph on this mount'))
				return
			}
			sx_objects_locked(mut srv, mut c, stream, req, mut guard)
		}
		'refs' {
			if guard == unsafe { nil } {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: no object graph on this mount'))
				return
			}
			mut sb := strings.new_builder(256)
			sb.write_string('[refs-result')
			for it in req.items {
				if it.is_element() && it.element().name == 'k' {
					k := sw_attr(it.element(), 'key')
					if k == '' {
						continue
					}
					if root := store_root(guard, k) {
						mh := cx.cx_multihash_encode('sha2-256', root) or {
							sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
								'E_XSP_STORE_INTERNAL: multihash encode failed'))
							return
						}
						sb.write_string(' [r key="${sw_msg_esc(k)}" present=true root::bytes=0x${mh.hex()}]')
					} else {
						sb.write_string(' [r key="${sw_msg_esc(k)}" present=false]')
					}
				}
			}
			sx_reply_locked(mut srv, c.id, stream, sx_sb_close(mut sb))
		}
		'refs-set' {
			if guard == unsafe { nil } {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: no object graph on this mount'))
				return
			}
			sx_refs_set_locked(mut srv, mut c, stream, req, mut guard)
		}
		'aliases' {
			mut sb := strings.new_builder(256)
			sb.write_string('[aliases-result')
			if req.attr('all') == 'true' {
				// prefix= narrows the listing to the aliases under it, sorted by
				// name (xsp_store_profile.md §3; #784: a remote journal's reopen
				// lists its tenant's stream heads, never the store's every alias —
				// five a journal entry — under this lock)
				pfx := req.attr('prefix')
				largs := if pfx != '' {
					[local, cx.mk_map([cx.mk_entry('prefix', cx.mk_string(pfx))])]
				} else {
					[local]
				}
				lst := store_stdlib_builtin_inner('store-list-aliases', largs) or {
					sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
						'E_XSP_STORE_INTERNAL: list-aliases failed'))
					return
				}
				if is_err_value(lst) {
					sx_error_locked(mut srv, c.id, stream, lst)
					return
				}
				if lst.is_element() {
					for it in lst.element().items {
						if it.is_element() && it.element().name == 'alias' {
							sb.write_string(' [a name="${sw_msg_esc(sw_attr(it.element(), 'name'))}" present=true hash="${sw_attr(it.element(),
								'hash')}"]')
						}
					}
				}
			}
			for it in req.items {
				if it.is_element() && it.element().name == 'k' {
					name := sw_attr(it.element(), 'name')
					if name == '' {
						continue
					}
					if e := svc_lane_refusal(local, name) {
						// cx-platform-store#188: a laned stream's aliases do not name its entries
						sx_error_locked(mut srv, c.id, stream, e)
						return
					}
					r := store_stdlib_builtin_inner('store-get-alias', [local, store_str(name)]) or {
						sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
							'E_XSP_STORE_INTERNAL: get-alias failed'))
						return
					}
					if r.is_scalar_node() {
						sb.write_string(' [a name="${sw_msg_esc(name)}" present=true hash="${sw_scalar(r)}"]')
					} else {
						sb.write_string(' [a name="${sw_msg_esc(name)}" present=false]')
					}
				}
			}
			sx_reply_locked(mut srv, c.id, stream, sx_sb_close(mut sb))
		}
		'aliases-set' {
			sx_aliases_set_locked(mut srv, mut c, stream, req, local)
		}
		'docs-put' {
			sx_docs_put_locked(mut srv, mut c, stream, req, local)
		}
		'log' {
			// stream 9 (the peer-lineage read): the E3 advance log, the
			// coordinate the wire reconcile/classify consumes. Read-only;
			// the porcelain builtin is the ONE producer (no second shape).
			r := store_stdlib_builtin_inner('store-log', [local]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: log failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r)
				return
			}
			mut sb := strings.new_builder(256)
			sb.write_string('[log-result')
			// store-log returns the advance sequence directly.
			mut seqn := []cx.Node{}
			if r.is_element() && r.element().name == code.seq_marker_name {
				// store_seq: the sequence marker element carries the refs
				seqn = r.element().items.clone()
			} else if r.is_element() {
				seqn = [r]
			} else if r.is_sequence_node() {
				seqn = r.sequence_node().items.clone()
			}
			// store-log answers one [ref epoch= plane= kind= key= pos= root=?]
			// per advance inside store_seq's marker element (the wire read the
			// marker as one item and filtered on a name store-log never emits,
			// so every log-result was empty — cx-private#1939); each goes out
			// as [advance …]
			for it in seqn {
				if it.is_element() && it.element().name == 'ref' {
					// on the wire each epoch is an [advance …] (`ref` is a
					// reserved element name in CX text: a [ref …] reply would
					// not parse — E207); the client names it ref again
					mut adv := it.element()
					adv.name = 'advance'
					sb.write_u8(` `)
					sb.write_string(render_canonical(cx.mk_element(adv)))
				}
			}
			sx_reply_locked(mut srv, c.id, stream, sx_sb_close(mut sb))
		}
		'status' {
			r := store_stdlib_builtin_inner('store-status', [local]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: status failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r)
				return
			}
			sx_reply_locked(mut srv, c.id, stream, render_canonical(r))
		}
		'gc' {
			r := store_stdlib_builtin_inner('store-gc', [local]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: gc failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r) // porcelain codes verbatim
				return
			}
			sx_reply_locked(mut srv, c.id, stream, render_canonical(r))
		}
		'mounts' {
			// daemon-level. OPEN MODE ONLY (§6.1): with no [grants] configured
			// the mutual gate stands; under grants the PEP above owns admin
			// and this row never fires.
			if c.authz == unsafe { nil } && !c.mutual {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_admin,
					'E_XSP_STORE_ADMIN: mounts requires a DID-proven principal (open mode — configure [grants …] for the VC-compiled PEP)'))
				return
			}
			mut names := srv.ctx.mounts.keys()
			names.sort()
			mut sb := '[mounts'
			for name in names {
				mnt := srv.ctx.mounts[name] or { continue }
				backend, readf, writef, listf := svc_mount_caps(mnt)
				sb += ' [mount name="${name}" backend="${backend}" read=${readf} write=${writef} list=${listf}]'
			}
			sx_reply_locked(mut srv, c.id, stream, sb + ']')
		}
		'config-reload' {
			if c.authz == unsafe { nil } && !c.mutual {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_admin,
					'E_XSP_STORE_ADMIN: config-reload requires a DID-proven principal (open mode — configure [grants …] for the VC-compiled PEP)'))
				return
			}
			if srv.ctx.reloader == unsafe { nil } {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_unsupported,
					'E_XSP_STORE_UNSUPPORTED: no daemon config to reload here'))
				return
			}
			// the reload runs with the server's lock free (it re-reads and
			// validates the config, and a store's added range indexes are
			// declared): every other session's traffic — a group's consensus
			// messages among it — goes on meanwhile (cx-platform-store#18 T-2)
			conn_id := c.id
			stdatomic.add_u64(&c.fence, 1) // lowered by sx_config_reload_run after its last push
			spawn sx_config_reload_run(mut srv, conn_id, stream)
		}
		'session' {
			// §5.0 surface 2: operational limits + a RESTATEMENT of the
			// transcript-confirmed set (never an extension).
			mut feats := 'heartbeat'
			if c.confirmed_features != '' {
				feats += ' ' + c.confirmed_features
			}
			sx_reply_locked(mut srv, c.id, stream, '[store-session profiles="${c.confirmed_profiles}" features="${feats}" liveness-ms=${srv.cfg.liveness_ms} pending-window=${srv.cfg.pending_window}]')
		}
		else {
			sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_unsupported,
				'E_XSP_STORE_UNSUPPORTED: unknown verb [${req.name}]'))
		}
	}
	// W4 §5: a write just landed in the lineage — wake the feeds now (the
	// sweeper covers writes arriving through the OTHER listeners). A no-op
	// when nothing advanced (each feed short-circuits at its index).
	sx_pump_all_feeds_locked(mut srv)
}

// sx_feed_names_revocations reports whether a [feed …] request's [planes …]
// names the revocations plane (the PEP-class discriminator, §7.1).
fn sx_feed_names_revocations(req cx.Element) bool {
	for it in req.items {
		if it.is_element() && it.element().name == 'planes' {
			for pit in it.element().items {
				t := authz_node_text(pit)
				if t.split(' ').contains('revocations') {
					return true
				}
			}
		}
	}
	return false
}

// ── result streams (list/iter/query — credit-governed, cancel + eos) ───────

fn sx_stream_start_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) {
	mut windowed := false
	mut window := i64(0)
	if req.has_attr('window') {
		window = req.attr('window').i64()
		if window < 1 {
			sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
				'E_XSP_STORE_WIRE: window= must be ≥ 1'))
			return
		}
		windowed = true
	}
	if stream in c.streams {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
			'E_XSP_STORE_WIRE: stream ${stream} already carries a live result stream'))
		return
	}
	mut items := []string{}
	match req.name {
		'journal-slice', 'journal-since', 'journal-query' {
			// S6 §4.3: the streamed journal pushdown verbs — same credit tail
			items = sxj_stream_items(mut srv, mut c, stream, req, local) or { return }
			// cx-platform-store#195: an empty since that carries wait-ms= waits here for an entry
			if items.len == 0 && sxj_since_park_locked(mut srv, mut c, stream, req, local, window,
				windowed) {
				return
			}
			sx_conn_read_mark(mut c, items.len)
		}
		'query-map' {
			// §4.4: the mapped relation — same credit tail, same row framing
			items = sxc_map_items(mut srv, mut c, stream, req, local) or { return }
		}
		'doc-query' {
			// §5.5: the rows the gate read after the read-at-T barrier
			key := '${c.id}/${stream}'
			items = srv.grp_doc_items[key] or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: doc-query reached its stream without its rows'))
				return
			}
			srv.grp_doc_items.delete(key)
		}
		'list' {
			r := store_stdlib_builtin_inner('store-list-docs', [local]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: list failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r)
				return
			}
			// store.md §6.7 slice 2 (#1939): at a class, the class-corpus
			// addresses (a true hash below the class never leaves)
			lcls := sx_vis_class_arg(local, req) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(vis_err_class, err.msg()))
				return
			}
			lms := store_for_guard(local) or { unsafe { nil } }
			if r.is_element() {
				for it in r.element().items {
					h := sw_scalar(it)
					if h != '' {
						if lcls != '' && lms != unsafe { nil } {
							if ch, _ := vis_class_view(lms, local, lcls, h) {
								items << '[hash "${ch}"]'
							}
							continue
						}
						items << '[hash "${h}"]'
					}
				}
			}
		}
		'iter' {
			r := store_stdlib_builtin_inner('store-iter-docs', [local]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: iter failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r)
				return
			}
			icls := sx_vis_class_arg(local, req) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(vis_err_class, err.msg()))
				return
			}
			ims := store_for_guard(local) or { unsafe { nil } }
			if r.is_element() {
				for entry in r.element().items {
					if entry.is_element() && entry.element().name == 'entry' {
						hash := sw_attr(entry.element(), 'hash')
						if icls != '' && ims != unsafe { nil } {
							// store.md §6.7 slice 2 (#1939): the class view
							ch, cnode := vis_class_view(ims, local, icls, hash) or { continue }
							cbody := if cnode.is_element() && cnode.element().name != '' {
								[cnode]
							} else {
								entry.element().items.clone()
							}
							cbin := cx.emit_ast_bin(cx.Document{
								elements: cbody
							})
							items << '[doc hash="${ch}" [body::bytes 0x${cbin.hex()}]]'
							continue
						}
						// the entry's items ARE the doc nodes; the body rides as
						// the framed ast_bin of that document (the get lane).
						bin := cx.emit_ast_bin(cx.Document{
							elements: entry.element().items.clone()
						})
						items << '[doc hash="${hash}" [body::bytes 0x${bin.hex()}]]'
					}
				}
			}
		}
		'query' {
			cxpath := req.attr('path')
			comp := req.attr('comp')
			if (cxpath == '') == (comp == '') {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
					'E_XSP_STORE_WIRE: query needs exactly one of path= / comp='))
				return
			}
			if comp != '' {
				// L99: the quoted planar comprehension's source text —
				// server-side membership + layers; rows ride [item …]
				// envelopes, one per event frame.
				planar_items, perr, pok := store_server_query_planar_items(local, comp)
				if !pok {
					sx_error_locked(mut srv, c.id, stream, perr)
					return
				}
				items << planar_items
				c.streams[stream] = &SxStream{
					items:    items
					credits:  window
					windowed: windowed
				}
				sx_pump_stream_locked(mut srv, mut c, stream)
				return
			}
			// cx-platform-store#55: a path query over a local store streams its
			// matches while its scan runs (the client's budget is per frame)
			if req.attr('class') == '' {
				sms, _, sok := store_get_open(local)
				if sok && !sms.placed && !store_remote_active(sms) && sms.backend != 'columnar'
					&& !store_columnar_pending(sms) {
					sx_query_scan_stream_locked(mut srv, mut c, stream, sms, cxpath.trim_space(),
						window, windowed)
					return
				}
			}
			// store.md §6.7: `class=` serves the class corpus (slice 2: the
			// session's binding decides it, sx_vis_gate)
			mut qargs := [local, store_str(cxpath)]
			if req.attr('class') != '' {
				qopts := cx.mk_element(cx.Element{
					name:  'map'
					attrs: [cx.Attribute{
						name:  'class'
						value: cx.sv_of(req.attr('class'))
					}]
				})
				qargs << qopts
			}
			r := store_stdlib_builtin_inner('store-query', qargs) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: query failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r)
				return
			}
			if r.is_element() {
				// The L97 flat relation: one [result doc= source= MATCH] tuple per
				// match, carried on the wire VERBATIM (parity by construction — the
				// wire frame IS the executor's tuple).
				for result in r.element().items {
					if result.is_element() && result.element().name == 'result' {
						items << store_wire_result_text(result)
					}
				}
			}
		}
		else {}
	}
	c.streams[stream] = &SxStream{
		items:    items
		credits:  window
		windowed: windowed
	}
	sx_pump_stream_locked(mut srv, mut c, stream)
}

// a stream pushes no frame into the last sx_out_room places of its
// connection's outbound queue: they stay for replies, errors and eos frames
const sx_out_room = 64

// a streaming query hands its matches to the stream every sx_scan_chunk documents
const sx_scan_chunk = 512

// SxScanPush is a streaming query's sink context: the stream its matches join
struct SxScanPush {
mut:
	srv    &StoreXspServer = unsafe { nil }
	conn   &SxConn         = unsafe { nil }
	stream i64
	src    string
}

// sx_scan_take — a streaming query's matches so far join its stream, which pushes
// what the queue has room for (the scan holds the session lock: see
// sx_pump_stream_locked). False stops the scan: its connection is gone.
fn sx_scan_take(ctx voidptr, rows []StoreQueryMatch) bool {
	mut p := unsafe { &SxScanPush(ctx) }
	if !p.conn.open {
		return false
	}
	mut s := p.conn.streams[p.stream] or { return false }
	for m in rows {
		s.items << store_wire_result_text(store_query_tuple(m.hash, p.src, m.node))
	}
	sx_pump_stream_locked(mut p.srv, mut p.conn, p.stream)
	return p.conn.open
}

// sx_query_scan_stream_locked answers a path query over a local store as its scan
// runs (cx-platform-store#55; xsp_store_profile.md §4.1): the scan hands its
// matches to the stream every sx_scan_chunk documents and the stream pushes them,
// so the first frames leave at once and no gap between two frames is longer than
// the scan between two matches — the query verb evaluated the whole scan first,
// and on a 1,000,000-document store sent nothing for 17-30 s (past the client's
// 30 s per-frame budget). The relation is the scan's own, row for row; a path the
// evaluator refuses answers its error frame before any result, as before.
fn sx_query_scan_stream_locked(mut srv StoreXspServer, mut c SxConn, stream i64, ms &MemStore, cxpath string, window i64, windowed bool) {
	c.streams[stream] = &SxStream{
		credits:  window
		windowed: windowed
		scanning: true
	}
	mut push := &SxScanPush{
		srv:    unsafe { &srv }
		conn:   unsafe { &c }
		stream: stream
		src:    store_source_ref(ms, cxpath)
	}
	sink := &StoreQuerySink{
		every: sx_scan_chunk
		take:  sx_scan_take
		ctx:   voidptr(push)
	}
	mut derived := map[string]string{}
	pairs, qerr, qok := store_query_scan_sink(ms, cxpath, unsafe { nil }, mut derived, sink)
	if !qok {
		c.streams.delete(stream)
		sx_error_locked(mut srv, c.id, stream, qerr)
		return
	}
	mut s := c.streams[stream] or { return }
	if !c.open {
		c.streams.delete(stream)
		return
	}
	for m in pairs {
		s.items << store_wire_result_text(store_query_tuple(m.hash, push.src, m.node))
	}
	s.scanning = false
	if sx_t192_on() {
		sx_t192('daemon: connection ${c.id} stream ${stream} scan done: ${s.items.len} results, ${s.sent} sent (${sx_conn_counts(c)})')
	}
	sx_pump_stream_locked(mut srv, mut c, stream)
}

// sx_conn_wrote — the writer wrote a frame: once a paced stream waits and the
// queue has drained to half, the paced streams push again (xsp_store_profile.md
// §4.1). Caller holds no lock.
// cx-platform-store#192: the writer waits for srv.mu here behind other sessions' turns, and
// writes none of the frames still queued while it waits; the peer, reading an unbounded stream,
// sends nothing meanwhile. That wait is the daemon's (its lock, the peer's answer in its hands),
// so the writer holds the connection while it waits, and the window resumes with the silence it
// had before the wait (xsp.md §5.1), as the reader's idle tick does (sx_reader_idle).
// The resume takes its ticket at the turn gate, as a frame turn does (box-p-rs192bk 851a2089: a
// query stream stood 30 s, 287 pings written and 11 frames back): srv.mu is first-fit, and the
// gate's next ticket polls and takes the lock the moment the turn before it leaves, so a writer
// waiting on the lock outside the gate lost every unlock for as long as turns kept coming — and
// every frame queued behind it, the pongs too, stood with it. In the gate it waits at most for the
// turns that arrived before it.
fn sx_conn_wrote(mut srv StoreXspServer, mut c SxConn) {
	if stdatomic.load_u64(&c.paced) == 0 || c.out.len > c.out.cap / 2 {
		return
	}
	before := sx_now_ms()
	stdatomic.store_u64(&c.wwait, 1)
	served0 := stdatomic.load_u64(&srv.turns.serving)
	srv.turns.enter()
	gated := sx_now_ms()
	srv.mu.lock()
	if sx_now_ms() - before > 1000 && sx_t192_on() {
		sx_t192('daemon: the writer of connection ${c.id} waited ${gated - before} ms at the gate (${stdatomic.load_u64(&srv.turns.serving) - served0} turns) and ${sx_now_ms() - gated} ms for srv.mu to resume its paced stream')
	}
	sx_conn_resume(mut c, before, sx_now_ms())
	stdatomic.store_u64(&c.wwait, 0)
	if c.open {
		stdatomic.store_u64(&c.paced, 0)
		for id in c.streams.keys() {
			mut s := c.streams[id] or { continue }
			if s.paced {
				s.paced = false
				sx_pump_stream_locked(mut srv, mut c, id)
			}
		}
	}
	srv.mu.unlock()
	srv.turns.leave()
}

// sx_pump_stream_locked pushes buffered results while credit remains; at the
// end of the set it emits the terminal eos event and drops the stream state.
// One result, one frame — ∂ frames are never coalesced (§5), and neither are
// these.
fn sx_pump_stream_locked(mut srv StoreXspServer, mut c SxConn, stream i64) {
	mut s := c.streams[stream] or { return }
	for s.sent < s.items.len {
		if s.windowed && s.credits <= 0 {
			return // window exhausted: the next credit frame resumes exactly here
		}
		if s.scanning && c.out.len >= c.out.cap / 2 {
			// cx-platform-store#55: the scan holds the session lock, so the writer
			// could not resume a paced stream (sx_conn_wrote takes the lock) — the
			// stream leaves half the queue free and pushes again at the scan's next
			// chunk, never marking itself paced while the scan runs
			return
		}
		if c.out.len >= c.out.cap - sx_out_room {
			// §4.1: the outbound queue paces the stream — the writer resumes it
			// here as it drains the queue (a full queue closed the connection)
			s.paced = true
			stdatomic.store_u64(&c.paced, 1)
			return
		}
		sx_event_locked(mut srv, c.id, stream, s.items[s.sent], false)
		s.sent++
		s.pushed_at = sx_now_ms()
		if s.windowed {
			s.credits--
		}
	}
	if s.scanning {
		return // the scan's later matches follow; its end sends the eos
	}
	sx_event_locked(mut srv, c.id, stream, '[eos count=${s.sent}]', true)
	if sx_t192_on() {
		sx_t192('daemon: connection ${c.id} stream ${stream} eos count=${s.sent} queued (${sx_conn_counts(c)})')
	}
	c.streams.delete(stream)
}

// ── the object wire (multihash addresses, verified puts) ───────────────────

// sx_object_missing — objects-have's answer for one address: MISSING when it
// is an erased root (§7b) or the store does not hold it. On the plaintext pack
// substrate the probe is a presence check over this session's sink, the page
// cache and the HELD-OPEN packs (has_object_held), with no refresh-on-miss and
// no read of the bytes: every new object of a write is a miss, and the pack
// read's refresh listed the store directory on each (cx-platform-store#59). A
// keyed store and a non-pack substrate answer through the getter as before.
fn sx_object_missing(guard &MemStore, digest []u8) bool {
	hx := digest.hex()
	// cx-platform-store#115 S3: the erased roots of tombstones the open left
	// unread are read first; a store that cannot read them answers MISSING
	// (fail-closed: an erased root is never served)
	if !store_erased_settle(guard) {
		return true
	}
	if hx in guard.erased_roots {
		return true
	}
	if _ := guard.obj_backend {
		return store_graph_getter(guard).get(digest) == none
	}
	if guard.obj_pack != unsafe { nil } && guard.enc_key_id == '' {
		if _ := guard.obj_sink.get(digest) {
			return false
		}
		if store_cache_key_own(digest) in guard.obj_cache {
			return false
		}
		return !guard.obj_pack.has_object_held(digest)
	}
	return store_graph_getter(guard).get(digest) == none
}

fn sx_objects_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, mut guard MemStore) {
	getter := store_graph_getter(guard)
	match req.name {
		'objects-have' {
			// reply the MISSING addresses only — the dedup-on-wire primitive.
			// §7b: an erased root counts MISSING even while its bytes await
			// reclamation — it cannot be fetched, so "have" would be a lie.
			mut sb := strings.new_builder(256)
			sb.write_string('[have-result')
			for it in req.items {
				if it.is_element() && it.element().name == 'o' {
					mh, _, digest := sx_mh_attr(it.element(), 'h') or {
						sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_address,
							'E_XSP_STORE_ADDRESS: objects-have: h must be a registered varint multihash (h::bytes=0x…)'))
						return
					}
					if sx_object_missing(guard, digest) {
						sb.write_string(' [o h::bytes=0x${mh.hex()}]')
					}
				}
			}
			sx_reply_locked(mut srv, c.id, stream, sx_sb_close(mut sb))
		}
		'objects-get' {
			// absent objects are omitted; each object self-verifies client-side.
			// §7b: a former root of a lawfully erased doc answers erased=true
			// and NEVER its bytes — the erased marker wins over physical
			// presence (the object may await reclamation; serving it would
			// leak lawfully erased content on the object wire).
			if !store_erased_settle(guard) {
				// cx-platform-store#115 S3: tombstones the open left unread could
				// not be read — the erased guard cannot be answered: fail-closed
				sx_error_locked(mut srv, c.id, stream, mk_err('cx-err:CXER1101',
					'E_STORE_BACKEND_UNREACHABLE: objects-get: erased tombstones unreadable'))
				return
			}
			mut sb := strings.new_builder(256)
			sb.write_string('[get-result')
			for it in req.items {
				if it.is_element() && it.element().name == 'o' {
					mh, _, digest := sx_mh_attr(it.element(), 'h') or {
						sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_address,
							'E_XSP_STORE_ADDRESS: objects-get: h must be a registered varint multihash (h::bytes=0x…)'))
						return
					}
					if digest.hex() in guard.erased_roots {
						sb.write_string(' [o h::bytes=0x${mh.hex()} erased=true]')
						continue
					}
					payload := getter.get(digest) or { continue }
					sb.write_string(' [o h::bytes=0x${mh.hex()} [bytes::bytes 0x${payload.hex()}]]')
				}
			}
			sx_reply_locked(mut srv, c.id, stream, sx_sb_close(mut sb))
		}
		'objects-put' {
			out := sx_objects_put_apply(mut guard, req)
			if out.ok {
				sx_reply_locked(mut srv, c.id, stream, out.reply)
			} else {
				sx_error_locked(mut srv, c.id, stream, out.err)
			}
		}
		else {}
	}
}

// sx_refs_set_locked advances store-key → root pointers: VALIDATE-THEN-APPLY
// under the op lock, all-or-nothing; a CAS mismatch is the one ref-conflict
// code CXER1114, verbatim. `expect::bytes=0x` (empty) = must-not-exist;
// absent expect = unconditional (content-addressed refs are immutable by
// construction — the CAS is for the mutable-pointer layer).
fn sx_refs_set_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, mut guard MemStore) {
	out := sx_refs_set_apply(mut guard, req)
	if out.ok {
		sx_reply_locked(mut srv, c.id, stream, out.reply)
	} else {
		sx_error_locked(mut srv, c.id, stream, out.err)
	}
}

// SxWriteOut — an object-graph write's answer: its reply, or the refusal
struct SxWriteOut {
	ok    bool
	reply string
	err   cx.Node
}

fn sx_write_refused(e cx.Node) SxWriteOut {
	return SxWriteOut{
		err: e
	}
}

// sx_graph_write runs objects-put or refs-set off the server's lock, through
// the store's group commit (sx_graph_group), then the answer and the feeds'
// wake-up under the server's lock
fn sx_graph_write(mut srv StoreXspServer, conn_id int, stream i64, req cx.Element, local cx.Node) {
	mut guard := store_for_guard(local) or {
		srv.mu.lock()
		sx_graph_answered_locked(mut srv, conn_id)
		srv.mu.unlock()
		return
	}
	out := sx_graph_group(mut guard, req)
	srv.mu.lock()
	defer {
		srv.mu.unlock()
	}
	if out.ok {
		sx_reply_locked(mut srv, conn_id, stream, out.reply)
	} else {
		sx_error_locked(mut srv, conn_id, stream, out.err)
	}
	// cx-platform-store#26: answered — the peer's silence counts again from here
	sx_graph_answered_locked(mut srv, conn_id)
	sx_pump_all_feeds_locked(mut srv)
}

// sx_graph_answered_locked ends a graph write's hold on its connection (gone already when
// the peer hung up meanwhile). Caller holds srv.mu.
fn sx_graph_answered_locked(mut srv StoreXspServer, conn_id int) {
	mut c := srv.conns[conn_id] or { return }
	sx_conn_graph_end(mut c, sx_now_ms())
}

fn sx_graph_apply(mut guard MemStore, req cx.Element) SxWriteOut {
	return if req.name == 'objects-put' {
		sx_objects_put_apply(mut guard, req)
	} else {
		sx_refs_set_apply(mut guard, req)
	}
}

// sx_graph_group — an object-graph write (objects-put, refs-set) through the
// store's group commit (cx-platform-store#17, #18 T-2; store.md §10.1): its
// objects and ref advances are validated and staged under the store's lock,
// and the lock is released before the device flush, which covers every write
// and append staged meanwhile. So the daemon's other writers (a replication
// group's applies among them) do not wait out each graph write's flush on the
// store's lock, and the answer still waits for the flush that covers it. A
// store without the group commit (another backend, read-only, or a scope
// already open on the lock) writes and flushes under the lock, as before.
fn sx_graph_group(mut ms MemStore, req cx.Element) SxWriteOut {
	store_lock_enter(mut ms)
	if ms.backend != 'cxpack' || ms.read_only || ms.flush_hold > 0 || ms.lock_depth != 1 {
		out := sx_graph_apply(mut ms, req)
		store_lock_exit(mut ms)
		return out
	}
	store_gc_init(mut ms)
	ms.flush_hold++
	out := sx_graph_apply(mut ms, req)
	ms.flush_hold--
	store_note_commit_level(mut ms, ms.durability)
	ms.gc_staged++
	ticket := ms.gc_staged
	store_lock_exit(mut ms)
	if !out.ok {
		// validate-then-apply: a refused write staged nothing of its own
		return out
	}
	store_gc_wait(mut ms, ticket) or {
		return sx_write_refused(mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: persist failed: ${err.msg()}'))
	}
	return out
}

// sx_graph_persist — a graph write's durability: inside a group-commit scope
// on a cxpack store (sx_graph_group's, or a caller's) the store is marked
// dirty and the scope's one cxpack flush lands it, as store_append defers;
// otherwise it flushes now
fn sx_graph_persist(mut guard MemStore) ! {
	if guard.flush_hold > 0 && guard.backend == 'cxpack' {
		guard.flush_dirty = true
		return
	}
	store_persist(mut guard)!
}

// sx_objects_put_apply — objects-put, VALIDATE-THEN-APPLY: every record's
// claimed address is verified against its bytes BEFORE anything is stored
// (§7a — never trust-the-label); one mismatch refuses the whole batch. The
// caller holds the store's lock.
fn sx_objects_put_apply(mut guard MemStore, req cx.Element) SxWriteOut {
	mut records := [][]u8{}
	for it in req.items {
		if it.is_element() && it.element().name == 'o' {
			_, algo, digest := sx_mh_attr(it.element(), 'h') or {
				return sx_write_refused(mk_err(sx_err_address, 'E_XSP_STORE_ADDRESS: objects-put: h must be a registered varint multihash (h::bytes=0x…)'))
			}
			pb := sx_bytes_child(it.element(), 'bytes') or {
				return sx_write_refused(mk_err(sx_err_body, 'E_XSP_STORE_BODY: objects-put: each [o] needs a [bytes::bytes 0x…] child'))
			}
			if algo != 'sha2-256' {
				return sx_write_refused(mk_err(sx_err_address, 'E_XSP_STORE_ADDRESS: objects-put: the object graph addresses with sha2-256 (got ${algo})'))
			}
			actual := sha256.sum256(pb)
			if !crypto_ct_equal(actual[..], digest) {
				return sx_write_refused(mk_err(sx_err_address, 'E_XSP_STORE_ADDRESS: objects-put: claimed address does not match the bytes'))
			}
			records << pb
		}
	}
	for pb in records {
		guard.obj_sink.put(pb)
	}
	sx_graph_persist(mut guard) or {
		return sx_write_refused(mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: persist failed: ${err.msg()}'))
	}
	return SxWriteOut{
		ok:    true
		reply: '[put-result stored=${records.len}]'
	}
}

// sx_refs_set_apply advances store-key → root pointers: VALIDATE-THEN-APPLY
// under the store's lock, all-or-nothing; a CAS mismatch is the one
// ref-conflict code CXER1114, verbatim. `expect::bytes=0x` (empty) =
// must-not-exist; absent expect = unconditional (content-addressed refs are
// immutable by construction — the CAS is for the mutable-pointer layer).
fn sx_refs_set_apply(mut guard MemStore, req cx.Element) SxWriteOut {
	// validate pass
	for it in req.items {
		if it.is_element() && it.element().name == 'r' {
			k := sw_attr(it.element(), 'key')
			if k == '' || !sw_has_attr(it.element(), 'expect') {
				continue
			}
			expect_img := sw_attr(it.element(), 'expect')
			mut expect_digest := []u8{}
			if expect_img != '0x' && expect_img != '' {
				mh := sx_hex_image(expect_img) or {
					return sx_write_refused(mk_err(sx_err_address, 'E_XSP_STORE_ADDRESS: refs-set: expect must be a varint multihash or empty (0x)'))
				}
				_, d := cx.cx_multihash_decode(mh) or {
					return sx_write_refused(mk_err(sx_err_address, 'E_XSP_STORE_ADDRESS: refs-set: ${err.msg()}'))
				}
				expect_digest = d.clone()
			}
			mut cur := []u8{}
			if cd := store_root(guard, k) {
				cur = cd.clone()
			}
			if cur.hex() != expect_digest.hex() {
				return sx_write_refused(mk_err('cx-err:CXER1114', 'E_STORE_REF_CONFLICT: ref ${sw_msg_esc(k)} is at ${cur.hex()}, expected ${expect_digest.hex()}'))
			}
		}
	}
	// the roots, all checked before any is applied
	mut keys := []string{}
	mut roots := [][]u8{}
	for it in req.items {
		if it.is_element() && it.element().name == 'r' {
			k := sw_attr(it.element(), 'key')
			if k == '' {
				continue
			}
			_, _, root := sx_mh_attr(it.element(), 'root') or {
				return sx_write_refused(mk_err(sx_err_address, 'E_XSP_STORE_ADDRESS: refs-set: root must be a registered varint multihash (root::bytes=0x…)'))
			}
			keys << k
			roots << root
		}
	}
	for i, k in keys {
		store_ref_advance_local(mut guard, k, roots[i]) // the E3 lineage funnel (§5.1)
	}
	sx_graph_persist(mut guard) or {
		return sx_write_refused(mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: persist failed: ${err.msg()}'))
	}
	return SxWriteOut{
		ok:    true
		reply: '[refs-set-result set=${keys.len}]'
	}
}

// sx_aliases_set_locked applies alias writes through the same local arm as an
// in-process set-alias; per-record expect="<hash>" is the refs-set CAS on the
// alias pointer layer (expect="" = must-not-exist), validate-then-apply,
// all-or-nothing. Faults ride verbatim: conflict CXER1114, target-presence
// CXER1121, read-only CXER1110 — the profile never remaps them.
fn sx_aliases_set_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) {
	// cx-platform-store#188: a laned stream's head never moves by alias
	for it in req.items {
		if it.is_element() && it.element().name == 'a' {
			if e := svc_lane_refusal(local, sw_attr(it.element(), 'name')) {
				sx_error_locked(mut srv, c.id, stream, e)
				return
			}
		}
	}
	// validate pass
	for it in req.items {
		if it.is_element() && it.element().name == 'a' {
			name := sw_attr(it.element(), 'name')
			if name == '' || !sw_has_attr(it.element(), 'expect') {
				continue
			}
			expect := sw_attr(it.element(), 'expect')
			mut cur := ''
			r := store_stdlib_builtin_inner('store-get-alias', [local, store_str(name)]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: get-alias failed'))
				return
			}
			if r.is_scalar_node() {
				cur = sw_scalar(r)
			}
			if cur != expect {
				sx_error_locked(mut srv, c.id, stream, mk_err('cx-err:CXER1114',
					'E_STORE_REF_CONFLICT: alias ${sw_msg_esc(name)} is at ${sw_msg_esc(cur)}, expected ${sw_msg_esc(expect)}'))
				return
			}
		}
	}
	// apply pass
	mut n := 0
	for it in req.items {
		if it.is_element() && it.element().name == 'a' {
			name := sw_attr(it.element(), 'name')
			hash := sw_attr(it.element(), 'hash')
			if name == '' || hash == '' {
				continue
			}
			r := store_stdlib_builtin_inner('store-set-alias', [local, store_str(name),
				store_str(hash)]) or {
				sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
					'E_XSP_STORE_INTERNAL: set-alias failed'))
				return
			}
			if is_err_value(r) {
				sx_error_locked(mut srv, c.id, stream, r) // CXER1121/1110, verbatim
				return
			}
			n++
		}
	}
	sx_reply_locked(mut srv, c.id, stream, '[aliases-set-result set=${n}]')
}

// sx_docs_put_locked — `docs-put` (cx-platform-store#26 slice 2, §4.1): the
// mount's put-docs, one commit under the daemon's own flush hold, all or
// nothing. Each `[d alias=? [body::bytes 0x…]]` carries one document as
// framed ast_bin (put's body lane); `alias=` absent = no alias. The answer
// is the addresses in request order; a refusal crosses VERBATIM with its
// item= (§4.1 error transparency).
fn sx_docs_put_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) {
	mut docs := []cx.Node{}
	mut names := []cx.Node{}
	for it in req.items {
		if !it.is_element() || it.element().name != 'd' {
			continue
		}
		d := it.element()
		doc := sxj_decode_value(d, 'body') or {
			sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
				'E_XSP_STORE_BODY: docs-put: item ${docs.len} needs a [body::bytes 0x…] child (framed ast_bin)'))
			return
		}
		docs << doc
		if sw_has_attr(d, 'alias') {
			if e := svc_lane_refusal(local, sw_attr(d, 'alias')) {
				// cx-platform-store#188: no entry written beside a laned stream's run
				sx_error_locked(mut srv, c.id, stream, e)
				return
			}
		}
		names << if sw_has_attr(d, 'alias') { store_str(sw_attr(d, 'alias')) } else { cx.mk_null() }
	}
	mut opts := [cx.mk_entry('aliases', store_seq(names))]
	if req.has_attr('durability') {
		opts << cx.mk_entry('durability', store_str(req.attr('durability')))
	}
	if req.has_attr('errs') {
		opts << cx.mk_entry('errs', cx.mk_string(req.attr('errs')))
	}
	// cx-platform-store#57: a large batch's pure work — each document's canonical text, address and
	// tree — on the prep workers (store_put_docs_preps), as the put-docs verb runs it on a local
	// store (#26). The mount's put-docs ran with no prepared documents, so the thread serving the
	// batch prepared all of them itself, one after another: 641 of its 13,441 samples through the
	// 1,000,000-document load (box-p-swg3w, store 691c668), 583 of them the address hash. The run
	// takes each prepared document in order and prepares any it was not handed, as before.
	args := [local, store_seq(docs), cx.mk_map(opts)]
	mut preps := []PutPrep{}
	if docs.len >= store_put_docs_prep_par_min {
		if pms := store_for_guard(local) {
			preps = store_put_docs_preps(pms, args)
			if preps.len == docs.len {
				sx_docs_put_preps++
			}
		}
	}
	mut r := cx.mk_null()
	if preps.len == docs.len {
		// each prepared document's object graph too (store_put_docs_graphs)
		// (the run builds them a chunk at a time, cx-platform-store#60)
		r = store_put_docs_run_g(args, preps, []DocGraph{})
	} else {
		r = store_stdlib_builtin_inner('store-put-docs', args) or {
			sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: put-docs failed'))
			return
		}
	}
	if is_err_value(r) {
		sx_error_locked(mut srv, c.id, stream, r) // the item's own code and item=, verbatim
		return
	}
	// store.md §6.9, §10.1 (cx-platform-store#58): the mount's text index follows the batch here,
	// inside the verb — the dispatch's guard holds the op-lock past the answer, and the index would
	// otherwise fold the batch at that guard's exit, after the collection below and after the client
	// had its answer (the last batch's fold garbage then stayed pooled and resident)
	if mut ms := store_for_guard(local) {
		if ms.ft_ix != unsafe { nil } {
			store_ft_index_follow(mut ms)
		}
		// store.md §6.5 (cx-platform-store#62, #65): the declared range indexes likewise, so the first
		// path or geo query after a load does not fold the whole load
		store_range_follow(mut ms)
		store_follow_done(mut ms)
	}
	reply := sx_docs_put_reply(r.element().items)
	sx_conn_bulk_mark(mut c, docs.len)
	// cx-platform-store#58: the batch's garbage goes back to the OS before the answer — the
	// decoded documents dropped here, the frame by the reader's return, then the collection
	n := docs.len
	docs = []cx.Node{}
	names = []cx.Node{}
	opts = []cx.MapEntry{}
	if n >= sx_bulk_release_docs {
		// the answer is held for the reader: the collection runs once its turn on this frame
		// has returned and nothing names the batch (sx_reader_release)
		if b := sx_frame_text('reply', stream, reply, false) {
			c.release_reply = b
			c.release_n = n
		}
		return
	}
	sx_reply_locked(mut srv, c.id, stream, reply)
}

// sx_docs_put_preps counts the docs-put batches whose documents were prepared on the prep workers
// (cx-platform-store#57; store_xsp_docs_put_prep_57_test.v reads it)
__global (
	sx_docs_put_preps u64
)

// sx_bulk_release_docs — the docs-put size from which the daemon returns the collector's idle
// pages before it answers (cx-platform-store#58): a bulk load's batches, not a few documents
const sx_bulk_release_docs = 4096

// sx_bulk_release runs an explicit collection after a docs-put of sx_bulk_release_docs documents
// or more (store.md §10.1 Resident memory, cx-platform-store#58): the collector's explicit collect
// returns every pooled page to the OS, so a daemon's resident set after a bulk load is its live
// heap, not the load's high water. A batch that size takes seconds; one collection is a small part.
fn sx_bulk_release(n int) {
	if n >= sx_bulk_release_docs {
		t0 := sx_now_ms()
		stdatomic.store_u64(&sx_gc_mark.started, u64(t0))
		gc_collect()
		t1 := sx_now_ms()
		stdatomic.store_u64(&sx_gc_mark.ended, u64(t1))
		if t1 - t0 > 100 && sx_t192_on() {
			sx_t192('daemon: a bulk release collection took ${t1 - t0} ms')
		}
	}
}

// sx_docs_put_reply renders put-docs' hashes as the docs-put-result reply in one builder
// (cx-platform-store#55): each `+=` copied the whole reply so far into a fresh string, so a
// 10,000-document batch (reference#22's load) allocated ~4 GB of transient strings under the
// server's lock, nearly all of them large allocations, each able to force a full collection of
// the daemon's heap (vgc_alloc_large -> vgc_force_collect) while every other session waited
fn sx_docs_put_reply(hashes []cx.Node) string {
	mut sb := strings.new_builder(32 + hashes.len * 80)
	sb.write_string('[docs-put-result')
	for h in hashes {
		sb.write_string(' [d hash="')
		sb.write_string(sw_scalar(h))
		sb.write_string('"]')
	}
	sb.write_u8(`]`)
	return sb.str()
}

// sx_sb_close ends a reply built in sb (its closing bracket) and hands back the string; the
// replies whose length follows the request (refs, aliases, log, objects-have, objects-get) build
// in a builder, never by `+=` (cx-platform-store#55: one copy of the reply so far per item)
fn sx_sb_close(mut sb strings.Builder) string {
	sb.write_u8(`]`)
	return sb.str()
}

// ── daemon wiring ──────────────────────────────────────────────────────────

// run_store_xsp_serve_loop is the CLI entry: builds the server state, spawns
// the liveness sweeper, and runs the accept loop until the listener closes.
pub fn run_store_xsp_serve_loop(server cx.Node, cfg XspConfig, ctx ServeContext, should_stop fn () bool) {
	mut srv := new_store_xsp_server(cfg, ctx)
	srv.groups = store_group_serve_start(cfg, ctx) or {
		eprintln('cx store-serve[xsp]: replication groups not started: ${err.msg()}')
		unsafe { nil }
	}
	spawn store_xsp_liveness_sweeper(mut srv)
	// W5 §7.1: one worker per configured [peer …] — dial, subscribe the
	// revocations plane, fold. An offline peer is lag, never an error state.
	store_xsp_peer_workers(mut srv)
	store_xsp_accept_loop(mut srv, server, should_stop)
	// teardown: close every connection so reader/writer threads drain
	srv.mu.lock()
	mut ids := srv.conns.keys()
	for id in ids {
		sx_close_conn_locked(mut srv, id)
	}
	srv.mu.unlock()
}

// sx_config_reload_run runs the daemon's reload off the server's lock, then
// answers the connection and pushes the fresh advert to every established
// session under it (§7a.1 F3; sx_readvertise_locked is idempotent on the
// generation, so the sweeper's later call is a no-op)
//
// The reload holds the sweep off from its apply to its reply: a sweep landing
// between them pushed the new generation's advert ahead of the reply, and the
// caller read the advert as its answer.
fn sx_config_reload_run(mut srv StoreXspServer, conn_id int, stream i64) {
	srv.mu.lock()
	srv.reloading++
	srv.mu.unlock()
	out := srv.ctx.reloader()
	eprintln(svc_reload_log(out, 'xsp'))
	srv.mu.lock()
	defer {
		// the caller's pings go off the lock again once the reply and the advert are queued
		if mut fc := srv.conns[conn_id] {
			stdatomic.sub_u64(&fc.fence, 1)
		}
		srv.mu.unlock()
	}
	srv.reloading--
	if out.err_code != '' {
		// the §3.13 refusal codes (CXER1711/1712), verbatim
		sx_error_locked(mut srv, conn_id, stream, mk_err(out.err_code, out.err_msg))
		return
	}
	ch := out.changed.join(' ')
	sx_reply_locked(mut srv, conn_id, stream, '[config-reload applied=${out.applied} generation=${out.gen} changed="${ch}"]')
	sx_readvertise_locked(mut srv)
}
