@[has_globals]
module store

import code { is_err_value, mk_err, render_canonical }
import cx
import encoding.hex
import sync
import time

// store_group_serve.v — a daemon's replication groups over the store wire
// (cx-private#784 S2; distributed_store.md §5.2). The [xsp [group …]]
// sections name the groups this daemon votes in; one GroupHost
// (store_group_host.v) holds their cores and their shared group log.
//
// The verbs:
// - `[group-step b=<hex>]` carries a batch of consensus messages from
//   another voter's daemon. Its session principal must be one of the
//   group's voter DIDs (a mutually authenticated daemon); anything else is
//   refused.
// - `[journal-append group= [event::bytes …] [attribution::bytes …]
//   [opts::bytes …]?]` is taken only by the group's leaseholder, which
//   proposes it and answers, once it has applied, the entry the single-node
//   append produced. Any other voter refuses `not-leaseholder` and names the
//   leader it knows (`leader=` its URL, or none). The append's event and
//   attribution travel as the journal verbs' framed values.
// - `[group-change group= voters="<ids>" [voter id= url= did=]*]` changes
//   the group's voters at its leaseholder (joint consensus); it answers once
//   the new configuration has committed. The joint configuration entry
//   carries every new voter's id, URL and DID, so each daemon learns how to
//   reach the voters it was not configured with.
// - The journal pushdown reads (`journal-read`, `journal-slice`, …) take
//   `group=` with either `read=linearizable` (only the leaseholder serves it,
//   after its read barrier) or `[at [head stream= seq=]…]` (a head-set: any
//   voter serves it once it has applied every named stream at or past its
//   position, within `wait-ms=`; otherwise `not-caught-up`). Without either
//   it is the replica profile, served as it is.
// - A daemon whose wall clock is past 80 % of the declared max-offset
//   (its offset monitor, store_group_clock.v; distributed_store.md §5.3)
//   stops serving: every append and read naming a group refuses
//   `CXER5063 E_XSP_STORE_CLOCK_OFFSET` with its offsets and the bound. It
//   keeps taking group-step, so it keeps voting.
// Every voter applies a committed append through the single-node append, on
// its own tenant store, at `durability: none`, with the group's applied
// index in the same store batch (store_group_journal.v): the group log is
// the write-ahead log.

const sx_err_not_leaseholder = 'cx-err:CXER5060' // E_XSP_STORE_NOT_LEASEHOLDER
const sx_err_group = 'cx-err:CXER5061' // E_XSP_STORE_GROUP
const sx_err_not_caught_up = 'cx-err:CXER5062' // E_XSP_STORE_NOT_CAUGHT_UP
const sx_err_clock_offset = 'cx-err:CXER5063' // E_XSP_STORE_CLOCK_OFFSET
const grp_change_timeout = 10 * time.second
const grp_read_wait_default = 1000 // ms, a head-set read's wait when wait-ms= is absent
const grp_read_wait_max = 10_000 // ms
const grp_read_verbs = ['journal-read', 'journal-slice', 'journal-since', 'journal-query',
	'journal-verify', 'journal-verify-slice', 'journal-fold', 'journal-fold-slice', 'journal-replay']
// the group's voter-local aliases: none of them is on the store's lineage
// (store_feed_append)
const grp_local_alias_prefix = 'cx-group/'
const grp_applied_alias = grp_local_alias_prefix + 'applied/'
const grp_rid_alias = grp_local_alias_prefix + 'rid/' // + group + '/' + rid: '<seq>' or '<seq> <stream hex>'
// cx-platform-store#28: the request-id table is a window over the log — the
// rid an entry applied is named by slot `<index mod window>`, and the entry
// that takes the slot next drops it, so a voter holds at most `window` ids.
// Every voter applies the same entries in the same order, so every voter
// drops the same ids. A client retries a request for at most its deadline
// (grp_client_deadline, 15 s); the window covers that at up to ~8,700
// appends a second.
const grp_rid_slot_alias = grp_local_alias_prefix + 'rids/' // + group + '/' + (index mod window): a rid
const grp_rid_window_default = 131072
// cx-platform-store#18 window 9 slice 2 (distributed_store.md §5.3, the
// timestamp index): each stream's newest stamp, and the stamps of the
// group's newest entries by stream and seq, held in slots `index mod window`
// as the request ids are, so a voter holds a bounded number of them
const grp_hlc_alias = grp_local_alias_prefix + 'hlc/' // + group + '/' + stream hex: its newest stamp
const grp_hlcs_alias = grp_local_alias_prefix + 'hlcs/' // + group + '/' + stream hex + '/' + seq: the stamp
const grp_hlc_slot_alias = grp_local_alias_prefix + 'hlcslot/' // + group + '/' + (index mod window): '<stream hex>/<seq> …'
const grp_hlc_dropped_alias = grp_local_alias_prefix + 'hlcdropped/' // + group: the highest stamp the index dropped
// grp_append_timeout is how long a group verb waits for its entry to commit or
// apply. A function, not a const (cx-platform-store#56): a const Duration is a
// word in the data segment, which the collector scans as roots, and
// 5,000,000,000 lies where the heap is mapped (~0x123000000-0x138000000 on
// box-2), so the object covering that address was never reclaimed.
@[inline]
fn grp_append_timeout() time.Duration {
	return 5 * time.second
}

@[heap]
struct GroupLink {
	id u32
mut:
	rb &RemoteBackend = unsafe { nil }
	q  chan []u8
	// what the peer answers its group protocol version into (window 7)
	pver &GrpPeerVersions = unsafe { nil }
}

struct GroupWire {
mut:
	links map[u32]&GroupLink
	// guards links: the drainer adds links (learn) and the join thread too
	// (grp_join_learn, cx-private#2036 kind5k)
	mu &sync.Mutex = sync.new_mutex()
}

fn (mut t GroupWire) send(to u32, payload []u8) {
	t.mu.@lock()
	mut l := t.links[to] or {
		t.mu.unlock()
		return
	}
	t.mu.unlock()
	// a full queue drops the batch: consensus resends what matters
	item := payload
	_ = l.q.try_push(&item)
}

fn grp_link_pump(mut l GroupLink) {
	for {
		p := <-l.q or { return }
		r, ok := xcl_exchange(l.rb, 'group-step', '[group-step b="${p.hex()}"]')
		if ok && !is_err_value(r) && r.is_element() && l.pver != unsafe { nil } {
			// `[ok v=N]`; a build of window 6 answers `[ok]` (§5.2 Mixed versions)
			v := r.element().attr('v').u32()
			l.pver.answered(l.id, if v > 0 { v } else { grp_transfer_version })
		}
	}
}

// grp_link_keepalive keeps a link's session up while the link carries
// nothing (cx-private#784 M3): two followers exchange no messages until the
// leader fails, and a session one of them dropped when its peer restarted
// was rebuilt — dial and handshake — inside the election, on the prevote
// itself. Every 500 ms an idle link connects if it is down (a peer that is
// down costs one refused dial) and probes if it has been quiet past the
// client's idle probe threshold; it ends with the link's queue.
fn grp_link_keepalive(mut l GroupLink) {
	for !l.q.closed {
		time.sleep(grp_link_keepalive_every)
		if l.q.len == 0 {
			xcl_keepalive(l.rb)
		}
	}
}

const grp_link_keepalive_every = 500 * time.millisecond

@[heap]
struct GroupJournal {
	group  string
	tenant string
mut:
	mu     &sync.Mutex = sync.new_mutex()
	local  cx.Node
	handle cx.Node
	open   bool
	// the group's document view (§5.5, store_group_docs.v): derived from
	// the journal, rebuilt when missing; each document's put stamp
	view      cx.Node
	view_open bool
	stamps    map[string]GrpHlc
	// every doc: stream's newest change, in stamp order (a read at T
	// consults the journal for the streams changed after T)
	recent []GrpRecent
}

@[heap]
struct GroupServe {
mut:
	host     &GroupHost = unsafe { nil }
	cmu      &sync.Mutex = sync.new_mutex() // guards cfgs: a voter change adds voters
	cfgs     map[string]XspGroup
	journals map[string]&GroupJournal
	wire     &GroupWire = unsafe { nil }
	// what each peer daemon answered its group protocol version (window 7)
	pver &GrpPeerVersions = unsafe { nil }
	// each group's copy to its backup (window 8, store_group_pitr.v)
	pitr map[string]&GrpPitr
	// the placement journal as this daemon's replica has applied it (§5.4)
	place &GrpPlacement = &GrpPlacement{}
	node     u32
	did      string
	seed     []u8
	// the request-id window (cx-platform-store#28); 0 = grp_rid_window_default
	rid_window int
	// the leaseholder's timestamp cache (§5.3, store_group_txn.v): per
	// group/stream hex the highest read served, per group the floor of the
	// lease (term) it was served under
	tmu         &sync.Mutex = sync.new_mutex()
	tsc         map[string]GrpHlc
	lease_floor map[string]GrpHlc
	lease_term  map[string]u64
	// each group's size and its write and read rates here (§5.4 The
	// rebalancer, store_group_rebalance.v)
	rmu    &sync.Mutex = sync.new_mutex()
	sizes  map[string]i64
	writes map[string]&GrpRate
	reads  map[string]&GrpRate
	// each group's last image-now answer too large for one frame, kept for
	// its parts (group-image-part, store_group_compact.v)
	imu      &sync.Mutex = sync.new_mutex()
	pages    map[string]GrpImagePages
	page_seq u64
}

// rid_slot moves the request-id window to the entry at `index`: the rids the
// slot named (applied `window` entries before) leave the table, and `rid`
// (an append's new request id, a move's ingested ones space-separated, or ''
// for an entry that records none) takes the slot. Runs inside the apply's
// store batch, in log order.
fn (gs &GroupServe) rid_slot(mut ms MemStore, group string, index u64, rid string) {
	w := u64(if gs.rid_window > 0 { gs.rid_window } else { grp_rid_window_default })
	skey := '${grp_rid_slot_alias}${group}/${index % w}'
	if old := store_alias(ms, skey) {
		for o in old.fields() {
			store_alias_delete_local(mut ms, '${grp_rid_alias}${group}/${o}')
		}
		if rid == '' {
			store_alias_delete_local(mut ms, skey)
		}
	}
	if rid != '' {
		store_alias_set_local(mut ms, skey, rid)
	}
}

// stamp_slot moves the timestamp index to the entry at `index` (§5.3): the
// stamps the slot named (applied `window` entries before) leave the index —
// the highest stamp the index ever dropped is kept, a read below it being
// too old to tell — and the entry's appends (`<stream hex>/<seq>` each; none
// for an entry that appended nothing) take the slot at stamp `st` and become
// their streams' newest. Runs inside the apply's store batch, in log order.
fn (gs &GroupServe) stamp_slot(mut ms MemStore, group string, index u64, appended []string, st GrpHlc) {
	w := u64(if gs.rid_window > 0 { gs.rid_window } else { grp_rid_window_default })
	skey := '${grp_hlc_slot_alias}${group}/${index % w}'
	// each append at `st`, or at its own stamp (`<stream hex>/<seq>@<stamp>`:
	// an owed resolution's appends, at their commit timestamp, §5.3)
	mut names := []string{}
	mut stamps := []GrpHlc{}
	for a0 in appended {
		ast := if a0.contains('@') { grp_hlc_parse(a0.all_after('@')) or { st } } else { st }
		if ast.wall == 0 {
			continue
		}
		names << a0.all_before('@')
		stamps << ast
	}
	if old := store_alias(ms, skey) {
		mut dropped := grp_hlc_parse(store_alias(ms, grp_hlc_dropped_alias + group) or { '' }) or {
			GrpHlc{}
		}
		for o in old.fields() {
			k := '${grp_hlcs_alias}${group}/${o}'
			if ost := grp_hlc_parse(store_alias(ms, k) or { '' }) {
				if dropped.less(ost) {
					dropped = ost
				}
			}
			store_alias_delete_local(mut ms, k)
		}
		store_alias_set_local(mut ms, grp_hlc_dropped_alias + group, dropped.str())
		if names.len == 0 {
			store_alias_delete_local(mut ms, skey)
		}
	}
	if names.len == 0 {
		return
	}
	for i, a in names {
		store_alias_set_local(mut ms, '${grp_hlcs_alias}${group}/${a}', stamps[i].str())
		store_alias_set_local(mut ms, '${grp_hlc_alias}${group}/${a.all_before('/')}', stamps[i].str())
	}
	store_alias_set_local(mut ms, skey, names.join(' '))
}

// grp_appended names an applied entry for the timestamp index:
// `<stream hex>/<seq>`.
fn grp_appended(re cx.Element) string {
	return '${grp_stream_key(jrn_entry_attr(re, 'stream')).bytes().hex()}/${jrn_entry_attr(re,
		'seq')}'
}

// grp_stream_key — one name for a journal's default stream, however spelled.
fn grp_stream_key(s string) string {
	return if s == '' || s == jrn_default_stream { '' } else { s }
}

// grp_seq_at answers the last seq of a stream (hex `sh`, `head` entries) a
// read at T sees (§5.3, the timestamp index): the whole stream when its
// newest stamp is at or below T, else the last entry whose stamp is — an
// entry the window no longer holds counting as below T. `oldest` is the
// highest stamp the window has dropped; a T below it cannot tell such an
// entry's side and refuses (reason=too-old).
fn grp_seq_at(ms &MemStore, group string, sh string, head i64, t GrpHlc, oldest ?GrpHlc) !i64 {
	newest := grp_hlc_parse(store_alias(ms, '${grp_hlc_alias}${group}/${sh}') or { '' }) or {
		return head
	}
	if !t.less(newest) {
		return head
	}
	if o := oldest {
		if t.less(o) {
			return error('too-old ${o.str()}')
		}
	}
	// the last seq whose stamp is absent (older than the window) or at or
	// below T: the predicate holds for a prefix of 1..head
	mut lo := i64(0)
	mut hi := head
	for lo < hi {
		mid := lo + (hi - lo + 1) / 2
		st := grp_hlc_parse(store_alias(ms, '${grp_hlcs_alias}${group}/${sh}/${mid}') or { '' }) or {
			lo = mid
			continue
		}
		if !t.less(st) {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo
}

// dropped_high answers the highest stamp the timestamp index has dropped:
// an entry it no longer holds is at or below it.
fn grp_dropped_high(ms &MemStore, group string) ?GrpHlc {
	return grp_hlc_parse(store_alias(ms, grp_hlc_dropped_alias + group) or { return none })
}


// store_group_serve_start opens the node's group host for every [group]
// the daemon votes in, restores each group's applied index from its store,
// and starts the threads. Returns nil when the daemon holds no group.
fn store_group_serve_start(cfg XspConfig, ctx ServeContext) !&GroupServe {
	if cfg.groups.len == 0 {
		return unsafe { nil }
	}
	node := cfg.groups[0].node
	dir := cfg.groups[0].dir
	mut gs := &GroupServe{
		wire: &GroupWire{}
		pver: &GrpPeerVersions{}
		node: node
		did:  cfg.identity_did
		seed: cfg.identity_seed
	}
	for g in cfg.groups {
		if g.node != node || g.dir != dir || g.log_durability != cfg.groups[0].log_durability {
			return error('[xsp [group]]: every group of one daemon names the same node=, dir= and log-durability=')
		}
		local := ctx.mounts[g.mount] or {
			return error('[xsp [group name=${g.name}]]: no mount `${g.mount}`')
		}
		gs.cfgs[g.name] = g
		if g.name != grp_placement_group {
			// cx-platform-store#182: a removal outside the group log is refused on this store
			if mut gms := store_for_guard(local) {
				gms.group_served = g.name
			}
		}
		gs.journals[g.name] = &GroupJournal{
			group:  g.name
			tenant: g.tenant
			local:  local
		}
		for v in g.voters {
			gs.link(v, g.mount)
		}
	}
	mut gsr := gs
	apply := fn [mut gsr] (group string, e GrpEntry) string {
		return gsr.apply(group, e)
	}
	learn := fn [mut gsr] (group string, data []u8) {
		gsr.learn(group, data)
	}
	mut h := group_host_open_flushed(node, dir, GrpCfg{}, cfg.groups[0].log_durability, gs.wire, apply)!
	h.pver = gs.pver
	// the log a leaseholder keeps for a voter behind it (§5.2 Compaction,
	// cx-private#2060): one host for the node's groups, so the smallest any
	// group names
	mut named := false
	for _, g in gs.cfgs {
		if g.keep_bytes >= 0 && (!named || g.keep_bytes < h.keep_bytes) {
			h.keep_bytes = g.keep_bytes
			named = true
		}
	}
	h.set_max_offset(cfg.max_offset_ms * 1_000_000)
	h.set_on_conf(learn)
	// a journal group sends images and compacts its log (§5.2 Compaction,
	// decision 179 (a)); set before add_group so a log opens at its image
	snap := fn [mut gsr] (group string) GrpSnapshot {
		return gsr.image(group)
	}
	install := fn [mut gsr] (group string, s GrpSnapshot) bool {
		return gsr.install_image(group, s)
	}
	h.set_snapshots(snap, install)
	// the install's slow half, off the drainer (cx-private#2073)
	take := fn [mut gsr] (group string, s GrpSnapshot) u64 {
		return gsr.take_image(group, s)
	}
	h.set_prefetch(take)
	for name, g in gs.cfgs {
		applied := gs.applied_index(name)
		h.add_group_conf(name, GrpConf{
			voters:   g.voters.filter(!it.joins && !it.learner).map(it.id)
			learners: g.voters.filter(it.learner).map(it.id)
		}, applied)
		if h.open_err != '' {
			return error('[xsp [group name=${name}]]: ${h.open_err}')
		}
		// the recorded version never goes down (§5.2 Mixed versions)
		lv := h.newest_log_version(name)
		if lv > grp_proto_version {
			return error('[xsp [group name=${name}]]: the group\'s log records group protocol version ${lv}; this build is version ${grp_proto_version} and does not start on it')
		}
	}
	gs.fill_voters(mut h)
	gs.host = h
	grp_serve_register(mut gs)
	h.start()
	gs.place_refresh()
	for name, g in gs.cfgs {
		if g.backup != '' {
			gs.pitr[name] = &GrpPitr{
				url: g.backup
			}
			spawn grp_pitr_run(mut gs, name)
		}
	}
	return gs
}

// fill_voters — every voter a group's restored configuration names, known by
// its url and DID (cx-platform-store#86). A restarted daemon's config may
// name fewer voters than its groups hold (the chart's pod 0 names itself
// alone, a joiner pod 0 and itself), and learn() takes the others from the
// configuration entries still in the group's log: a compacted group's log
// holds none of them, and its image names its voters by id alone. Without a
// voter's url this daemon cannot take an image from it (take_image_locked)
// and its refusals name no leader. A node id is one daemon across the
// node's groups, so a voter missing from one group's config is taken from
// another's (the placement group's log is never compacted and keeps every
// [voters] its joins named).
fn (mut gs GroupServe) fill_voters(mut h GroupHost) {
	mut known := map[u32]XspGroupVoter{}
	for _, g in gs.cfgs {
		for v in g.voters {
			if v.url != '' && v.id !in known {
				known[v.id] = v
			}
		}
	}
	mut adds := map[string][]XspGroupVoter{}
	for name, g in gs.cfgs {
		st := h.status(name) or { continue }
		for id in st.voters {
			if g.voters.any(it.id == id) {
				continue
			}
			v := known[id] or { continue }
			adds[name] << grp_voter_copy(v, false)
		}
		for id in st.learners {
			if g.voters.any(it.id == id) || adds[name].any(it.id == id) {
				continue
			}
			v := known[id] or { continue }
			adds[name] << grp_voter_copy(v, true)
		}
	}
	for name, vs in adds {
		g := gs.cfgs[name] or { continue }
		mut voters := g.voters.clone()
		voters << vs
		gs.cfgs[name] = XspGroup{
			...g
			voters: voters
		}
		for v in vs {
			gs.link(v, g.mount)
		}
	}
}

// grp_voter_copy — voter `v` of another group's config as one this group
// names (joins=true, or a learner), its strings this config's own
fn grp_voter_copy(v XspGroupVoter, learner bool) XspGroupVoter {
	return XspGroupVoter{
		id:      v.id
		url:     v.url.clone()
		did:     v.did.clone()
		joins:   !learner
		zone:    v.zone.clone()
		region:  v.region.clone()
		learner: learner
	}
}

// link opens the message queue to voter `v`'s daemon (never to this one).
// Called before the host starts, then on the drainer thread (learn) and the
// join's (grp_join_learn); the wire's lock keeps one link per voter.
fn (mut gs GroupServe) link(v XspGroupVoter, mount string) {
	if v.id == gs.node || v.url == '' {
		return
	}
	gs.wire.mu.@lock()
	defer {
		gs.wire.mu.unlock()
	}
	if v.id in gs.wire.links {
		return
	}
	a := v.url.replace('xsps://', '').replace('xsp://', '')
	host := a.all_before_last(':')
	port := a.all_after_last(':').int()
	tls := v.url.starts_with('xsps://')
	mut l := &GroupLink{
		id: v.id
		rb: &RemoteBackend{
			scheme: 'cx-store+xsp'
			host:   host
			port:   port
			dir:    mount
			xsp:    &XspClientSession{
				mu:       sync.new_mutex()
				tls:      tls
				host:     host
				port:     port
				tenant:   mount
				endpoint: '${if tls { 'tls' } else { 'tcp' }}://${host}:${port}'
				did:      gs.did
				seed:     gs.seed
			}
		}
		q:    chan []u8{cap: 256}
		pver: gs.pver
	}
	gs.wire.links[v.id] = l
	spawn grp_link_pump(mut l)
	spawn grp_link_keepalive(mut l)
}

// group_cfg — the group's configuration as this daemon knows it now
fn (mut gs GroupServe) group_cfg(name string) ?XspGroup {
	gs.cmu.@lock()
	defer {
		gs.cmu.unlock()
	}
	return gs.cfgs[name] or { return none }
}

// voter_did — `did` is a voter of one of this daemon's groups
fn (mut gs GroupServe) voter_did(did string) bool {
	gs.cmu.@lock()
	defer {
		gs.cmu.unlock()
	}
	for _, g in gs.cfgs {
		if g.voters.any(it.did == did) {
			return true
		}
	}
	return false
}

// the daemons' GroupServes by their DID, for the join thread
// (grp_join_learn): a daemon's join runs beside its xsp loop, which owns the
// GroupServe; tests run several daemons in one process
@[heap]
struct GrpServeReg {
mut:
	by_did map[string]&GroupServe
}

__global (
	g_grp_serve_reg voidptr
)

const g_grp_serve_lock = &sync.Mutex(sync.new_mutex())

// caller holds g_grp_serve_lock
fn grp_serve_reg() &GrpServeReg {
	if g_grp_serve_reg == unsafe { nil } {
		r := &GrpServeReg{}
		g_grp_serve_reg = voidptr(r)
	}
	return unsafe { &GrpServeReg(g_grp_serve_reg) }
}

fn grp_serve_register(mut gs GroupServe) {
	g_grp_serve_lock.@lock()
	defer {
		g_grp_serve_lock.unlock()
	}
	mut r := grp_serve_reg()
	r.by_did[gs.did] = gs
}

fn grp_serve_unregister(did string) {
	g_grp_serve_lock.@lock()
	defer {
		g_grp_serve_lock.unlock()
	}
	mut r := grp_serve_reg()
	r.by_did.delete(did)
}

fn grp_serve_of(did string) ?&GroupServe {
	g_grp_serve_lock.@lock()
	defer {
		g_grp_serve_lock.unlock()
	}
	mut r := grp_serve_reg()
	return r.by_did[did] or { return none }
}

// grp_join_learn — the voters a leaseholder's group-status `st` names by
// address ([voter id= url= did=]), learned by the GroupServe of the daemon
// `did` (cx-private#2036 kind5k): a joiner's [group]s name pod 0 and itself
// alone, a compacted group's log holds none of its configuration entries and
// its image names voters by id, so a leaseholder elected after the joiner's
// config was written was no voter the joiner took a group-step from — it
// refused every image and append, and the leaseholder read 'learner 4 holds
// 0' for good. The join reads the status before each of its steps.
pub fn grp_join_learn(did string, group string, st cx.Element) {
	mut gs := grp_serve_of(did) or { return }
	gs.learn(group, render_canonical(cx.mk_element(st)).bytes())
}

// learn takes the voters a configuration entry names (`[voters [voter id=
// url= did=]…]`) and adds the ones this daemon was not configured with, with
// a link to each.
fn (mut gs GroupServe) learn(group string, data []u8) {
	doc := cx.parse(data.bytestr()) or { return }
	if doc.elements.len == 0 || !doc.elements[0].is_element() {
		return
	}
	root := doc.elements[0].element()
	gs.cmu.@lock()
	g := gs.cfgs[group] or {
		gs.cmu.unlock()
		return
	}
	mut voters := g.voters.clone()
	mut added := []XspGroupVoter{}
	for item in root.items {
		if !item.is_element() || item.element().name != 'voter' {
			continue
		}
		v := item.element()
		id := v.attr('id').u32()
		if id == 0 || voters.any(it.id == id) {
			continue
		}
		nv := XspGroupVoter{
			id:     id
			url:    v.attr('url')
			did:    v.attr('did')
			joins:  true
			zone:   v.attr('zone')
			region: v.attr('region')
		}
		voters << nv
		added << nv
	}
	if added.len > 0 {
		gs.cfgs[group] = XspGroup{
			...g
			voters: voters
		}
	}
	gs.cmu.unlock()
	for v in added {
		gs.link(v, g.mount)
	}
}

// stream_head — how far this voter has applied `stream` of the group's
// journal (its head seq; 0 when the stream is empty)
fn (mut gs GroupServe) stream_head(group string, stream string) i64 {
	mut gj := gs.journals[group] or { return 0 }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach() or { return 0 }
	mut j, _, ok := jrn_get_open(h)
	if !ok {
		return 0
	}
	jrn_refresh_head(mut j, stream)
	if !jrn_is_default(stream) {
		st := jrn_named_get(j, stream) or { return 0 }
		return i64(st.head_seq)
	}
	return i64(j.head_seq)
}

// the journal of `group`, attached writable on first use (caller holds gj.mu)
fn (mut gj GroupJournal) attach() !cx.Node {
	if !gj.open {
		h := jrn_attach([gj.local, store_str(gj.tenant), cx.mk_empty_map()]) or {
			return error('group ${gj.group}: cannot attach journal tenant ${gj.tenant}')
		}
		if is_err_value(h) {
			return error('group ${gj.group}: cannot attach journal tenant ${gj.tenant}: ${render_canonical(h)}')
		}
		gj.handle = h
		gj.open = true
	}
	return gj.handle
}

fn (mut gs GroupServe) applied_index(group string) u64 {
	mut gj := gs.journals[group] or { return 0 }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach() or { return 0 }
	j, _, ok := jrn_get_open(h)
	if !ok {
		return 0
	}
	v := jrn_store_get_alias(j.store_id, grp_applied_alias + group) or { return 0 }
	return v.u64()
}

// place_refresh folds the placement journal's entries this daemon's
// replica of group placement has applied since the last fold (§5.4)
fn (mut gs GroupServe) place_refresh() {
	mut gj := gs.journals[grp_placement_group] or { return }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach() or { return }
	mut place := gs.place
	grp_placement_fold_journal(mut place, h)
}

// apply runs one committed append through the single-node append, with the
// group's applied index in the same store batch.
// grp_apply_release ends a voter's apply scope (its store batch). A refs
// checkpoint the batch makes due runs off the apply, as the group-commit
// leader's does (store.md §10.1; cx-platform-store#18 T-2): written
// synchronously, it held every voter's apply 30-80 ms each ~2,600 refs, and
// every append committed meanwhile waited for it.
// The batch flushes at durability none whatever the entry wrote (§5.2, §5.3
// Applying them): the group log, flushed full, is its write-ahead log. A
// journal append notes none itself; a transaction's entry, a move's step and
// a replayed request id write only aliases, which flushed at the store's
// default (full) — a store fsync on every voter for each step of a commit.
fn grp_apply_release(mut ms MemStore) ! {
	was := ms.bg_ckpt
	ms.bg_ckpt = true
	defer {
		ms.bg_ckpt = was
	}
	store_note_commit_level(mut ms, .nosync)
	store_flush_release(mut ms)!
}

fn (mut gs GroupServe) apply(group string, e GrpEntry) string {
	res := gs.apply_one(group, e)
	gs.note_apply(group, e.data.len)
	if grp_is_payload_delete(e.data) || grp_is_payload_erase(e.data) {
		// cx-platform-store#179 / #182: the log is cut through the delete or the erase
		// (store_group_delete.v)
		gs.cut_for_delete(group, e.index - 1)
	} else {
		gs.maybe_compact(group, e.index)
	}
	if group == grp_placement_group {
		gs.place_refresh()
	}
	return res
}

fn (mut gs GroupServe) apply_one(group string, e GrpEntry) string {
	mut gj := gs.journals[group] or {
		return render_canonical(mk_err(sx_err_group, 'no group ${group}'))
	}
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach() or { return render_canonical(mk_err(sx_err_group, err.msg())) }
	// the leaseholder's stamp (§5.3) moves this voter's HLC past it
	stamp, body := grp_entry_stamp(e.data)
	if stamp.wall > 0 && gs.host != unsafe { nil } {
		mut host := gs.host
		host.hlc_observe(stamp)
	}
	doc := cx.parse(body.bytestr()) or {
		return render_canonical(mk_err(sx_err_group,
			'group ${group}: entry ${e.index} is not an append'))
	}
	if doc.elements.len == 0 || !doc.elements[0].is_element() {
		return render_canonical(mk_err(sx_err_group,
			'group ${group}: entry ${e.index} is not an append'))
	}
	req := doc.elements[0].element()
	if req.name.starts_with('txn-') {
		// a transaction's intent, record or resolution (§5.3, store_group_txn.v)
		return gs.apply_txn(group, e, stamp, req, h)
	}
	if req.name == 'shred-walk' {
		// an erasure the group replicated: the walk on this voter's store
		// (cx-private#2035, store_shred_reach.v)
		return gs.apply_shred(group, e, req, h)
	}
	if req.name == grp_payload_delete {
		// a delete-doc the group replicates (cx-platform-store#179, store_group_delete.v)
		return gs.apply_payload_delete(group, e, req, h)
	}
	if req.name == grp_payload_erase {
		// the wire's erase the group replicates (cx-platform-store#182, store_group_delete.v)
		return gs.apply_payload_erase(group, e, req, h)
	}
	if req.name in ['move-ingest', 'move-freeze', 'move-thaw'] {
		// an ownership move's step (§5.4, store_group_move.v)
		return gs.apply_move(group, e, req, h)
	}
	event := sxj_decode_value(req, 'event') or {
		return render_canonical(mk_err(sx_err_body,
			'E_XSP_STORE_BODY: journal-append needs [event::bytes …]'))
	}
	attribution := sxj_decode_value(req, 'attribution') or {
		return render_canonical(mk_err(sx_err_body,
			'E_XSP_STORE_BODY: journal-append needs [attribution::bytes …]'))
	}
	mut args := [h, event, grp_with_durability_none(attribution)]
	if o := sxj_decode_value(req, 'opts') {
		args << o
	}
	j, _, ok := jrn_get_open(h)
	if !ok {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: journal closed'))
	}
	mut ms := store_lookup(j.store_id) or {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: store gone'))
	}
	// The whole apply runs under the store's lock (the flush hold takes it,
	// blocking): a voter's apply must decide the same way on every voter, and
	// a store call refused for contention with this daemon's request threads
	// (E_STORE_HANDLE_RACE) read as "no such request id" once and appended a
	// retry a second time on that voter alone (store#18 window 4).
	store_flush_hold(mut ms)
	// a request id applied before (a client's retry after a lost answer)
	// answers the entry it appended then, and appends nothing: every voter
	// decides this the same way, in log order
	rid := req.attr('rid')
	rkey := '${grp_rid_alias}${group}/${rid}'
	if rid != '' {
		if seen := store_alias(ms, rkey) {
			seq := seen.all_before(' ').i64()
			mut rargs := [h, jrn_int(seq)]
			if seen.contains(' ') {
				strm := hex.decode(seen.all_after(' ')) or { []u8{} }
				rargs << jrn_str(strm.bytestr())
			}
			mut prior := jrn_read(rargs) or { mk_err(sx_err_group, 'group ${group}: read failed') }
			if !is_err_value(prior) && !(prior.is_element() && prior.element().name == 'entry') {
				// distributed_store.md §5.2: the first entry was dropped by a later
				// one of a stream that keeps only its newest entry — the append
				// did commit; the caller reads the head, as after a conflict
				prior = mk_err(jrn_err_stale_tail, 'E_JOURNAL_STALE_TAIL: request ${rid} appended seq ${seq}, which a later entry has dropped (the stream keeps only its newest entry); read the head (distributed_store.md §5.2)')
			}
			gs.rid_slot(mut ms, group, e.index, '')
			gs.stamp_slot(mut ms, group, e.index, []string{}, GrpHlc{})
			store_alias_set_local(mut ms, grp_applied_alias + group, '${e.index}')
			ms.flush_dirty = true
			grp_apply_release(mut ms) or {
				return render_canonical(mk_err(sx_err_group,
					'group ${group}: store flush failed: ${err.msg()}'))
			}
			return render_canonical(prior)
		}
	}
	// the resolutions the writer owes this group ride its request, applied
	// first in the same entry (§5.3 What the coordinator owes)
	mut owed := []string{}
	gs.apply_owed(mut ms, group, h, req, mut owed)
	// a stream a transaction's intent holds takes no plain append until the
	// intent is resolved (§5.3): the writer retries
	ikey := '${grp_intent_alias}${group}/${grp_stream_key(jrn_map_get(attribution, 'stream') or {
		''
	}).bytes().hex()}'
	// an aggregate frozen for its move (§5.4) takes no append in this group
	fkey := grp_frozen_key(group, jrn_map_get(attribution, 'stream') or { '' })
	res := if held := store_alias(ms, ikey) {
		grp_txn_push_refusal(held, 'a transaction\'s intent holds the stream')
	} else if to := store_alias(ms, fkey) {
		grp_frozen_refusal(jrn_map_get(attribution, 'stream') or { '' }, to)
	} else if grp_is_doc_stream(jrn_map_get(attribution, 'stream') or { '' }) {
		// a placed document store's put, delete or alias (§5.5)
		gs.doc_append(mut gj, mut ms, group, h, jrn_map_get(attribution, 'stream') or { '' },
			event, stamp, args)
	} else {
		grp_lag_append(mut ms, group, h, jrn_map_get(attribution, 'stream') or { '' }, args)
	}
	if res.is_element() && res.element().name == 'entry' {
		re := res.element()
		owed << grp_appended(re)
		gs.stamp_slot(mut ms, group, e.index, owed, stamp)
	} else {
		gs.stamp_slot(mut ms, group, e.index, owed, GrpHlc{})
	}
	if rid != '' && res.is_element() && res.element().name == 'entry' {
		re := res.element()
		strm := jrn_entry_attr(re, 'stream')
		store_alias_set_local(mut ms, rkey, jrn_entry_attr(re, 'seq') + if strm == '' {
			''
		} else {
			' ' + strm.bytes().hex()
		})
		gs.rid_slot(mut ms, group, e.index, rid)
	} else {
		gs.rid_slot(mut ms, group, e.index, '')
	}
	store_alias_set_local(mut ms, grp_applied_alias + group, '${e.index}')
	ms.flush_dirty = true
	grp_apply_release(mut ms) or {
		return render_canonical(mk_err(sx_err_group,
			'group ${group}: store flush failed: ${err.msg()}'))
	}
	return render_canonical(res)
}

// the attribution map with `durability: none` (the group log made it durable)
fn grp_with_durability_none(attribution cx.Node) cx.Node {
	if !attribution.is_map_node() {
		return attribution
	}
	mut entries := []cx.MapEntry{}
	for e in attribution.map_entries() {
		if e.key_image_is('durability') {
			continue
		}
		entries << e
	}
	entries << cx.mk_entry('durability', cx.mk_string('none'))
	return cx.mk_map(entries)
}

// ── the verbs ─────────────────────────────────────────────────────────────

fn sx_group_step_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	if gs == unsafe { nil } {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: this daemon holds no replication group'))
		return
	}
	if !gs.voter_did(c.principal) {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_admin,
			"E_XSP_STORE_ADMIN: group-step is taken only from a voter daemon of one of this daemon's groups"))
		return
	}
	payload := hex.decode(req.attr('b')) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: group-step needs b=<hex>'))
		return
	}
	gs.host.receive(payload) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: group-step refused: ${err.msg()}'))
		return
	}
	sx_reply_locked(mut srv, c.id, stream, '[ok v="${grp_proto_version}"]')
}

fn sx_journal_append_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	g := if gs == unsafe { nil } { XspGroup{} } else { gs.group_cfg(group) or { XspGroup{} } }
	if g.name == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	st := gs.host.status(group) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	if r := grp_clock_refusal(mut gs, g) {
		sx_error_locked(mut srv, c.id, stream, r)
		return
	}
	// a transfer's target holds an append while it campaigns (§5.2 Leaseholder
	// transfer): grp_append_wait's proposal waits for the lease it is winning
	if !st.leaseholder && !gs.host.transfer_campaigning(group) {
		sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
		return
	}
	// the stamp goes above every read of the stream this lease served (§5.3)
	akey := grp_stream_key(jrn_map_get(sxj_decode_value(req, 'attribution') or { cx.mk_empty_map() },
		'stream') or { '' })
	// routing (§5.4): a group the placement routes to takes only the
	// aggregates it routes there
	mut place := gs.place
	if place.places(group) {
		target := place.group_for(g.tenant, akey)
		if target != group {
			sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: aggregate `${akey}` of tenant ${g.tenant} is routed to group ${if target == '' {
				'none'
			} else {
				target
			}}, not ${group} (placement=${place.position()})'))
			return
		}
	}
	data := render_canonical(cx.mk_element(req)).bytes()
	conn_id := c.id
	floor := grp_append_floor(mut gs, group, akey, st.term, req)
	spawn grp_append_wait(mut srv, mut gs, group, data, floor, conn_id, stream)
}

// grp_append_wait proposes the append and answers the connection once it has
// applied here (never under the server's lock while it waits).
fn grp_append_wait(mut srv StoreXspServer, mut gs GroupServe, group string, data []u8, floor GrpHlc, conn_id int, stream i64) {
	res := gs.host.propose_stamped(group, data, grp_append_timeout(), floor) or {
		msg := err.msg()
		srv.mu.lock()
		if msg.starts_with('not-leaseholder') {
			lead := msg.all_after('not-leaseholder ').u32()
			sx_error_locked(mut srv, conn_id, stream, grp_not_leaseholder(gs.group_cfg(group) or {
				XspGroup{}
			}, lead))
		} else {
			sx_error_locked(mut srv, conn_id, stream, mk_err(sx_err_group,
				'E_XSP_STORE_GROUP: ${msg}'))
		}
		srv.mu.unlock()
		return
	}
	srv.mu.lock()
	doc := cx.parse(res) or { cx.Document{} }
	if doc.elements.len == 1 && is_err_value(doc.elements[0]) {
		sx_error_locked(mut srv, conn_id, stream, doc.elements[0])
	} else {
		sx_reply_locked(mut srv, conn_id, stream, res)
	}
	srv.mu.unlock()
}

// grp_clock_refusal answers CXER5063 when this daemon is fenced: its wall
// clock is past 80 % of the declared max-offset (distributed_store.md §5.3).
fn grp_clock_refusal(mut gs GroupServe, g XspGroup) ?cx.Node {
	fenced, offsets, max := gs.host.clock_fence()
	if !fenced {
		return none
	}
	return mk_err(sx_err_clock_offset, 'E_XSP_STORE_CLOCK_OFFSET: this daemon of group `${g.name}` stops serving: its wall clock is past 80 % of max-offset; offsets="${offsets}" max-offset=${max / 1_000_000}ms')
}

fn grp_not_leaseholder(g XspGroup, leader u32) cx.Node {
	mut url := ''
	mut did := ''
	for v in g.voters {
		if v.id == leader {
			url = v.url
			did = v.did
		}
	}
	return mk_err(sx_err_not_leaseholder, 'E_XSP_STORE_NOT_LEASEHOLDER: this voter of group `${g.name}` is not its leaseholder; leader=${if url == '' {
		'none'
	} else {
		url
	}}${if did == '' { '' } else { ' leader-did=' + did }}')
}

fn grp_not_caught_up(g XspGroup, behind string, wait_ms int, leader u32) cx.Node {
	mut url := ''
	mut did := ''
	for v in g.voters {
		if v.id == leader {
			url = v.url
			did = v.did
		}
	}
	return mk_err(sx_err_not_caught_up, 'E_XSP_STORE_NOT_CAUGHT_UP: this voter of group `${g.name}` has applied ${behind} after ${wait_ms} ms; leader=${if url == '' {
		'none'
	} else {
		url
	}}${if did == '' { '' } else { ' leader-did=' + did }}')
}

// ── voter changes ─────────────────────────────────────────────────────────

fn sx_group_change_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	g := if gs == unsafe { nil } { XspGroup{} } else { gs.group_cfg(group) or { XspGroup{} } }
	if g.name == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	// cx-private#2036 slice S7: a cluster with a join secret admits a voter
	// change from a principal that is no voter of this daemon's groups only
	// with a valid join token (a self-joining node, or the operator)
	if why := grp_join_refusal(srv.cfg, req.attr('token'), gs.voter_did(c.principal), time.now().unix()) {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_admin, 'E_XSP_STORE_ADMIN: group-change: ${why}'))
		return
	}
	if req.attr('learner') != '' {
		sx_group_learner_locked(mut srv, mut c, stream, req, g)
		return
	}
	ids := req.attr('voters').fields().map(it.u32())
	if ids.len == 0 || ids.any(it == 0) {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: group-change needs voters="<id> <id> …" (ids > 0)'))
		return
	}
	mut known := map[u32]XspGroupVoter{}
	for v in g.voters {
		known[v.id] = v
	}
	for item in req.items {
		if !item.is_element() || item.element().name != 'voter' {
			continue
		}
		e := item.element()
		id := e.attr('id').u32()
		url := e.attr('url')
		did := e.attr('did')
		if id == 0 || did == '' || (!url.starts_with('xsp://') && !url.starts_with('xsps://')) {
			sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
				'E_XSP_STORE_BODY: group-change [voter] needs id= (> 0), did= and url=xsp://host:port or xsps://host:port'))
			return
		}
		known[id] = XspGroupVoter{
			id:     id
			url:    url
			did:    did
			zone:   e.attr('zone')
			region: e.attr('region')
		}
	}
	mut desc := '[voters'
	for id in ids {
		v := known[id] or {
			sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
				'E_XSP_STORE_BODY: group-change: voter ${id} is not one this daemon knows; name it with [voter id=${id} url= did=]'))
			return
		}
		desc += ' [voter id=${v.id} url="${v.url}" did="${v.did}"'
		if v.zone != '' || v.region != '' {
			desc += ' zone="${v.zone}" region="${v.region}"'
		}
		desc += ']'
	}
	desc += ']'
	// the new voters, and the learners that stay, under the group's policy
	// (§5.2 Zones and regions)
	placed := known.values().filter(it.id in ids || it.learner)
	grp_placement_check(g.survive, placed, ids) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: ${err.msg()}'))
		return
	}
	st := gs.host.status(group) or { GroupStatus{} }
	if !st.leaseholder {
		sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
		return
	}
	conn_id := c.id
	spawn grp_change_wait(mut srv, mut gs, g, ids, desc.bytes(), conn_id, stream)
}

fn grp_change_wait(mut srv StoreXspServer, mut gs GroupServe, g XspGroup, ids []u32, data []u8, conn_id int, stream i64) {
	gs.host.change_voters(g.name, ids, data, grp_change_timeout) or {
		msg := err.msg()
		srv.mu.lock()
		if msg.starts_with('not-leaseholder') {
			sx_error_locked(mut srv, conn_id, stream, grp_not_leaseholder(g, msg.all_after('not-leaseholder ').u32()))
		} else {
			sx_error_locked(mut srv, conn_id, stream, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${msg}'))
		}
		srv.mu.unlock()
		return
	}
	srv.mu.lock()
	sx_reply_locked(mut srv, conn_id, stream, '[group-conf group="${g.name}" voters="${ids.map(it.str()).join(' ')}"]')
	srv.mu.unlock()
}

// sx_group_transfer_locked serves `[group-transfer group= to=<id>]` (§5.2
// Leaseholder transfer) at the group's leaseholder: `[group-transfer-ok
// group= leader=]` once `to` leads; elsewhere not-leaseholder; an abandoned
// transfer CXER5061.
fn sx_group_transfer_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	g := if gs == unsafe { nil } { XspGroup{} } else { gs.group_cfg(group) or { XspGroup{} } }
	if g.name == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	to := req.attr('to').u32()
	if to == 0 {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: group-transfer needs to=<voter id> (> 0)'))
		return
	}
	st := gs.host.status(group) or { GroupStatus{} }
	if !st.leaseholder {
		sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
		return
	}
	conn_id := c.id
	spawn grp_transfer_wait(mut srv, mut gs, g, to, conn_id, stream)
}

fn grp_transfer_wait(mut srv StoreXspServer, mut gs GroupServe, g XspGroup, to u32, conn_id int, stream i64) {
	gs.host.transfer(g.name, to, grp_change_timeout) or {
		msg := err.msg()
		srv.mu.lock()
		if msg.starts_with('not-leaseholder') {
			sx_error_locked(mut srv, conn_id, stream, grp_not_leaseholder(g, msg.all_after('not-leaseholder ').u32()))
		} else {
			sx_error_locked(mut srv, conn_id, stream, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${g.name}: ${msg}'))
		}
		srv.mu.unlock()
		return
	}
	srv.mu.lock()
	sx_reply_locked(mut srv, conn_id, stream, '[group-transfer-ok group="${g.name}" leader="${to}"]')
	srv.mu.unlock()
}

// ── reads (§5.2 Reads, CONS-1 (a)) ────────────────────────────────────────

struct GrpHead {
	stream string
	seq    i64
}

// the head-set of a read: [at [head stream=? seq=]…]
fn grp_heads_of(req cx.Element) ![]GrpHead {
	mut out := []GrpHead{}
	for item in req.items {
		if !item.is_element() || item.element().name != 'at' {
			continue
		}
		for h in item.element().items {
			if !h.is_element() {
				continue
			}
			e := h.element()
			if e.name != 'head' || !e.has_attr('seq') || e.attr('seq').i64() < 0 {
				return error('E_XSP_STORE_BODY: a head-set is [at [head stream=? seq=<n >= 0>]…]')
			}
			out << GrpHead{
				stream: e.attr('stream')
				seq:    e.attr('seq').i64()
			}
		}
	}
	return out
}

// grp_read_gate_locked applies the group's read rule to a journal read that
// names `group=`: true when it has taken the request (refused it, or started
// the wait that serves it later), false when the read is served as it is.
fn grp_read_gate_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) bool {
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
	mut rr := gs.rate(true, group)
	rr.add(1)
	if r := grp_clock_refusal(mut gs, g) {
		sx_error_locked(mut srv, c.id, stream, r)
		return true
	}
	mode := req.attr('read')
	if mode !in ['', 'replica', 'linearizable'] {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: read= is replica or linearizable'))
		return true
	}
	heads := grp_heads_of(req) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body, err.msg()))
		return true
	}
	if mode == 'linearizable' && heads.len > 0 {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: a read is linearizable or at a head-set, not both'))
		return true
	}
	if mode != 'linearizable' && heads.len == 0 {
		return false
	}
	mut wait_ms := grp_read_wait_default
	if req.has_attr('wait-ms') {
		wait_ms = req.attr('wait-ms').int()
		if wait_ms < 0 {
			wait_ms = 0
		}
		if wait_ms > grp_read_wait_max {
			wait_ms = grp_read_wait_max
		}
	}
	if mode == 'linearizable' {
		st := gs.host.status(group) or { GroupStatus{} }
		if !st.leaseholder {
			sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
			return true
		}
	}
	conn_id := c.id
	spawn grp_read_wait(mut srv, mut gs, g, mode, heads, wait_ms, req, conn_id, stream)
	return true
}

// grp_read_wait waits off the server's lock (the leaseholder's read barrier,
// or a head-set's positions), then serves the read through the ordinary
// dispatch, or answers why it cannot.
fn grp_read_wait(mut srv StoreXspServer, mut gs GroupServe, g XspGroup, mode string, heads []GrpHead, wait_ms int, req cx.Element, conn_id int, stream i64) {
	if mode == 'linearizable' {
		gs.host.read_barrier(g.name, grp_append_timeout()) or {
			msg := err.msg()
			srv.mu.lock()
			if msg.starts_with('not-leaseholder') {
				sx_error_locked(mut srv, conn_id, stream, grp_not_leaseholder(g, msg.all_after('not-leaseholder ').u32()))
			} else {
				sx_error_locked(mut srv, conn_id, stream, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${msg}'))
			}
			srv.mu.unlock()
			return
		}
		// a stream a transaction's intent holds: refused as an append is,
		// the reader pushes the holder and reads again (§5.3 Reads that meet
		// an intent) — a committed transaction's append is never missed
		if refusal := gs.read_refusal(g.name, grp_stream_key(req.attr('stream'))) {
			srv.mu.lock()
			sx_error_locked(mut srv, conn_id, stream, refusal)
			srv.mu.unlock()
			return
		}
	} else {
		deadline := time.now().add(i64(wait_ms) * time.millisecond)
		for {
			mut behind := ''
			for h in heads {
				at := gs.stream_head(g.name, h.stream)
				if at < h.seq {
					behind = 'stream `${h.stream}` to ${at}, not ${h.seq}'
					break
				}
			}
			if behind == '' {
				break
			}
			if time.now() > deadline {
				st := gs.host.status(g.name) or { GroupStatus{} }
				srv.mu.lock()
				sx_error_locked(mut srv, conn_id, stream, grp_not_caught_up(g, behind, wait_ms,
					st.leader))
				srv.mu.unlock()
				return
			}
			time.sleep(time.millisecond)
		}
	}
	srv.mu.lock()
	mut c := srv.conns[conn_id] or {
		srv.mu.unlock()
		return
	}
	key := '${conn_id}/${stream}'
	srv.grp_gated[key] = true
	sx_dispatch_verb_locked(mut srv, mut c, stream, req)
	srv.grp_gated.delete(key)
	srv.mu.unlock()
}

// store_group_change implements [$store:group-change $store $group [voters
// [voter id= url=? did=?]…]]: `group-change` to the daemon the handle is on,
// following a `not-leaseholder` refusal to the leader it names while an
// election settles. Its answer is the leaseholder's [group-conf …].
// store_group_transfer — `[$store:group-transfer $store $group $to]`: the
// group's lease moved to voter `$to` over the store wire (§5.2 Leaseholder
// transfer), following not-leaseholder refusals to the leader they name.
fn store_group_transfer(args []cx.Node) ?cx.Node {
	usage := 'E_ARG: group-transfer expects ($store $group $to) — $to a voter id'
	if args.len < 3 {
		return mk_err('cx-err:CXER0108', usage)
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	if !store_remote_active(ms) || ms.remote.xsp == unsafe { nil } {
		return mk_err('cx-err:CXER5012',
			'E_XSP_STORE_UNSUPPORTED: group-transfer is a daemon-level op — it requires a cx-store+xsp:// handle')
	}
	group := if args[1].is_scalar_node() { args[1].string_value() } else { '' }
	to := if args[2].is_scalar_node() { args[2].string_value().trim_space() } else { '' }
	if group == '' || to == '' || to.u32() == 0 || to.u32().str() != to {
		return mk_err('cx-err:CXER0108', usage)
	}
	req := '[group-transfer group="${group}" to="${to}"]'
	mut rb := ms.remote
	for attempt in 0 .. 20 {
		r, okx := xcl_exchange(rb, 'group-transfer', req)
		if okx && is_err_value(r) && render_canonical(r).contains('CXER5060') {
			lead := render_canonical(r).all_after('leader=').all_before('"').all_before(' ').all_before("'")
			if lead != '' && lead != 'none' {
				rb = jrn_group_peer(ms.remote, lead.all_before("'"))
			}
			time.sleep(i64(50 + 50 * attempt) * time.millisecond)
			continue
		}
		if !okx {
			time.sleep(i64(50 + 50 * attempt) * time.millisecond)
			continue
		}
		return r
	}
	return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: no leaseholder took the transfer')
}

fn store_group_change(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err('cx-err:CXER0108', 'E_ARG: group-change expects ($store $group [voters [voter id= url=? did=?]…])')
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	if !store_remote_active(ms) || ms.remote.xsp == unsafe { nil } {
		return mk_err('cx-err:CXER5012',
			'E_XSP_STORE_UNSUPPORTED: group-change is a daemon-level op — it requires a cx-store+xsp:// handle')
	}
	group := if args[1].is_scalar_node() { args[1].string_value() } else { '' }
	if group == '' || !args[2].is_element() || args[2].element().name != 'voters' {
		return mk_err('cx-err:CXER0108', 'E_ARG: group-change expects ($store $group [voters [voter id= url=? did=?]…])')
	}
	mut ids := []string{}
	mut named := ''
	for item in args[2].element().items {
		if !item.is_element() || item.element().name != 'voter' {
			continue
		}
		v := item.element()
		ids << v.attr('id')
		if v.attr('url') != '' || v.attr('did') != '' {
			named += ' [voter id=${v.attr('id')} url="${v.attr('url')}" did="${v.attr('did')}"]'
		}
	}
	req := '[group-change group="${group}" voters="${ids.join(' ')}"${named}]'
	mut rb := ms.remote
	for attempt in 0 .. 20 {
		r, okx := xcl_exchange(rb, 'group-change', req)
		if okx && is_err_value(r) && render_canonical(r).contains('CXER5060') {
			lead := render_canonical(r).all_after('leader=').all_before('"').all_before(' ').all_before("'")
			if lead != '' && lead != 'none' {
				rb = jrn_group_peer(ms.remote, lead.all_before("'"))
			}
			time.sleep(i64(50 + 50 * attempt) * time.millisecond)
			continue
		}
		if !okx {
			time.sleep(i64(50 + 50 * attempt) * time.millisecond)
			continue
		}
		return r
	}
	return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: no leaseholder took the voter change')
}
