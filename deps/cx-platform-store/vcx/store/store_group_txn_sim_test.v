module store

import code { is_err_value, render_canonical }
import cx
import os
import testenv

// store_group_txn_sim_test.v — transactions under the deterministic
// simulation (cx-platform-store#18 window 9; distributed_store.md §5.3; the
// design document's §5 transaction scenarios). Three nodes, each a real
// GroupHost and GroupServe holding every group, their journals on in-memory
// stores (a kill loses them, and a restart re-applies the group log); one
// clock, 1 ms steps; a network that delays, drops and cuts. Clients are the
// coordinator of `[$journal:txn …]` step by step — the record pending, the
// intents, staging, committed, the resolutions; pushes and recovery on a
// conflict — against the real apply, txn-read, txn-push and txn-check. A
// transfer between two groups commits in one round trip, as the client does
// (§5.3 Commit in one round trip): its reads again at S, the anchor's intent
// staging the record at S (the leaseholder's bound on S checked as the
// daemon checks it), the other intent; both held at or below S with the
// entries they fix, it is committed and answered, and the commit at the
// anchor and the other group's resolution are owed — carried by the
// client's next intents to their groups or sent on their own after 10 ms,
// the other group noting the intent it resolves ahead of the anchor's
// record until a [forget …] the client carries once the anchor's landed.
// Otherwise (an intent above S, S refused, a client set `nostage`) it
// commits once per group
// (§5.3 Commit, once per group): the commit at the anchor (txn-resolve
// commit=true: the record committed and the anchor's intent resolved in one
// entry), then the other group's resolution. Every other host-txn-bank
// client writes without reading, so its intents can be held at S (a read at
// S keeps the client's own writes above it). One within a group runs
// pending, staging, committed. (The
// simulated client sends its two intents one after the other, where the
// client sends them at once: the commit waits for both either way, so the
// order they land in decides nothing.)
//
// Scenarios (rows of tooling/group_faults.cx, `host-` prefixed):
//   txn-bank             transfers across 2 to 5 groups under leaseholder
//                        kills, partitions and clock-rate skew
//   txn-offset-in-bound  wall-clock offsets up to 0.8 x max-offset: no
//                        node is fenced, the history stays serializable
//   txn-abandoned        clients die in pending, in staging, between their
//                        intents (the record staging at S, or none), with
//                        their commit in flight, with a commit at S
//                        answered and both resolutions owed, with only the
//                        other group's owed, and with only the anchor's
//                        owed (the other group's landed first): the others
//                        push and recover them
//   txn-deadlock         two clients write two streams in opposite orders
// Checked on every run: every transfer is whole (its debit and its credit,
// or neither); every committed history passes tooling/txncheck.cx; every
// transfer of a live client commits within its retries.

struct TsRng {
mut:
	x u64
}

fn (mut r TsRng) next() u64 {
	mut x := r.x
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.x = x
	return x
}

fn (mut r TsRng) intn(n int) int {
	return if n <= 0 { 0 } else { int(r.next() % u64(n)) }
}

fn (mut r TsRng) chance(ppm int) bool {
	return r.intn(1_000_000) < ppm
}

@[heap]
struct TsDisk {
mut:
	data []u8
}

fn (mut d TsDisk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d TsDisk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d TsDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d TsDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d TsDisk) close() {}

struct TsMsg {
	at      i64
	from    u32
	to      u32
	payload []u8
}

struct TsLink {
	from u32
mut:
	s &TxSim
}

fn (mut l TsLink) send(to u32, payload []u8) {
	l.s.send(l.from, to, payload)
}

// a node's wall clock: real time from a fixed epoch, plus its offset
struct TsClock {
	id u32
	s  &TxSim
}

const ts_epoch = i64(1_790_000_000) * 1_000_000_000

fn (c TsClock) wall() i64 {
	return ts_epoch + c.s.t + (c.s.wall_off[c.id] or { 0 })
}

@[heap]
struct TsNode {
	id u32
mut:
	up       bool
	boots    int
	disk     &TsDisk     = unsafe { nil }
	host     &GroupHost  = unsafe { nil }
	gs       &GroupServe = unsafe { nil }
	rate_ppm i64
}

fn (n &TsNode) local(t i64) i64 {
	return t + t * n.rate_ppm / 1_000_000
}

// one transfer: a debit of `src` (in group `sg`) and a credit of `dst` (in `dg`)
struct TsTransfer {
	sg  string
	src string
	dg  string
	dst string
}

// a request in flight to a group's leaseholder
struct TsCall {
	kind  string // read | log | push | check
	group string
	req   cx.Element
	data  []u8
	floor GrpHlc
mut:
	node  u32
	boots int
	w     &GroupWaiter = unsafe { nil }
	abort bool // a push whose answer waits on the abort it proposed
	ans   cx.Node = cx.mk_empty_map()
}

// a client: the coordinator of its transfers, one step at a time
@[heap]
struct TsClient {
	id int
mut:
	todo      []TsTransfer
	k         int // the transfer it runs
	alive     bool = true
	attempt   int
	floor     GrpHlc
	txn       string
	ts        GrpHlc
	commit    GrpHlc
	phase     string
	call      ?TsCall
	wait_till i64
	reads     []string // '<stream> <seq> <vals>' per read, src first
	vals      []string // the two values it appends
	intents   []string
	retry     string // the push refusal the attempt ended on
	retry_g   string
	committed int
	failed    int
	die_in    string // abandoned: the phase it dies in
	once      bool   // a transfer between two groups: the once-per-group commit
	staged    bool   // host-txn-abandoned: commit through pending and staging anyway
	blind     bool   // its transfers between two groups write without reading
	nostage   bool   // never stages: the once-per-group commit of three round trips
	one       bool   // this attempt commits in one round trip (§5.3)
	stage     GrpHlc // its staging timestamp S
	fixed     int    // intents whose answer carried the entry its resolution applies
	carried   []int  // the owed resolutions the request in flight carries
	owed      []&TsOwed
}

// a resolution a client owes a group after a commit in one round trip (§5.3
// What the coordinator owes): carried by its intents to the group, else sent
// on its own after the owed delay (another group's with early=true, so the
// group notes the intent for a recovery); or the [forget …] that drops that
// note, carried once the anchor's has landed
@[heap]
struct TsOwed {
	group string
	text  string // the [owed …] item a request to the group carries
	req   []u8   // the resolution sent on its own
	ts    GrpHlc
	after int  // what lands first: the anchor's owed resolution (-1: none)
	lazy  bool // carried only (a [forget …])
	first int  // the transaction's anchor owed resolution (its own index at the anchor)
	since i64
mut:
	oc     &TsClient = unsafe { nil } // the call it is sent on alone
	sent   bool
	done   bool
	landed bool
}

@[heap]
struct TxSim {
mut:
	me        &TxSim = unsafe { nil }
	rng       TsRng
	t         i64
	groups    []string
	ids       []u32
	nodes     map[u32]&TsNode
	net       []TsMsg
	cut       map[u32]bool
	drop_ppm  int
	wall_off  map[u32]i64
	clients   []&TsClient
	attempts  []string // the history's transactions: '<id>|<txn element without status>'
	commits   map[string]bool
	unknown   map[string]bool // attempts of a dead client
	fail      string
	kills     int
	fences    int
	one_rt    int // commits in one round trip
	refused_s int // staging timestamps the anchor's leaseholder refused
	owed_dead int // clients dead owing a resolution
	max_retry int = 80
}

fn ts_new(seed u64, ngroups int) &TxSim {
	mut s := &TxSim{
		rng: TsRng{
			x: seed * 0x9E3779B97F4A7C15 + 7
		}
		ids: [u32(1), 2, 3]
	}
	s.me = s
	for g in 0 .. ngroups {
		s.groups << 'g${g + 1}'
	}
	for id in s.ids {
		s.nodes[id] = &TsNode{
			id:       id
			disk:     &TsDisk{}
			rate_ppm: i64(s.rng.intn(18_000)) - 9_000
		}
		s.start(id)
	}
	return s
}

fn (mut s TxSim) failf(msg string) {
	if s.fail == '' {
		s.fail = 't=${s.t / 1_000_000}ms: ${msg}'
	}
}

fn (mut s TxSim) start(id u32) {
	mut n := s.nodes[id] or { return }
	if n.up {
		return
	}
	n.boots++
	mut gs := &GroupServe{}
	for g in s.groups {
		gs.journals[g] = &GroupJournal{
			group:  g
			tenant: 't'
			local:  store_open_impl('mem://', '', '', false, true, map[string]string{})
		}
	}
	mut gsr := gs
	apply := fn [mut gsr] (group string, e GrpEntry) string {
		return gsr.apply(group, e)
	}
	mut h := group_host_open_on(id, n.disk, GrpCfg{}, TsLink{
		from: id
		s:    s.me
	}, apply, s.rng.next()) or {
		s.failf('node ${id} cannot reopen its group log: ${err.msg()}')
		return
	}
	h.quiet = true
	h.set_clock(TsClock{
		id: id
		s:  s.me
	})
	for g in s.groups {
		h.add_group_at(g, s.ids, 0, n.local(s.t))
	}
	gs.host = h
	n.host = h
	n.gs = gs
	n.up = true
}

fn (mut s TxSim) kill(id u32) {
	mut n := s.nodes[id] or { return }
	if !n.up {
		return
	}
	s.kills++
	n.up = false
	n.host = unsafe { nil }
	n.gs = unsafe { nil }
	mut keep := []TsMsg{}
	for m in s.net {
		if m.to != id {
			keep << m
		}
	}
	s.net = keep
}

fn (mut s TxSim) send(from u32, to u32, payload []u8) {
	if s.rng.chance(s.drop_ppm) {
		return
	}
	s.net << TsMsg{
		at:      s.t + 200_000 + i64(s.rng.intn(2_800_000))
		from:    from
		to:      to
		payload: payload
	}
}

// the node holding `group`'s lease, or 0
fn (s &TxSim) holder(group string) u32 {
	for id in s.ids {
		n := s.nodes[id] or { continue }
		if !n.up {
			continue
		}
		mut h := n.host
		st := h.status(group) or { continue }
		if st.leaseholder {
			return id
		}
	}
	return 0
}

// one millisecond: deliver, tick, drain, check the fence, then the clients
fn (mut s TxSim) step() {
	s.t += 1_000_000
	mut due := []TsMsg{}
	mut later := []TsMsg{}
	for m in s.net {
		if m.at <= s.t {
			due << m
		} else {
			later << m
		}
	}
	s.net = later
	for m in due {
		mut n := s.nodes[m.to] or { continue }
		if !n.up || s.cut[m.to] || s.cut[m.from] {
			continue
		}
		mut h := n.host
		h.receive_at(n.local(s.t), m.payload) or {
			s.failf('node ${m.to} refused a batch: ${err.msg()}')
		}
		h.drain() or { s.failf('node ${m.to} drain: ${err.msg()}') }
	}
	for id in s.ids {
		mut n := s.nodes[id] or { continue }
		if !n.up {
			continue
		}
		mut h := n.host
		h.tick_at(n.local(s.t))
		h.drain() or { s.failf('node ${id} drain: ${err.msg()}') }
		if h.mon.fenced {
			s.fences++
		}
	}
	for c in s.clients {
		mut cc := c
		s.client_step(mut cc)
	}
}

fn (mut s TxSim) run(ms int) {
	for _ in 0 .. ms {
		s.step()
		if s.fail != '' {
			return
		}
	}
}

// ── the client: the coordinator of §5.3, step by step ─────────────────────

fn ts_el(name string, attrs map[string]string) cx.Element {
	mut a := []cx.Attribute{}
	for k, v in attrs {
		a << cx.Attribute{
			name:  k
			value: cx.sv_of(v)
		}
	}
	return cx.Element{
		name:  name
		attrs: a
	}
}

fn ts_attr(stream string) cx.Node {
	return cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')), cx.mk_entry('authority',
		cx.mk_string('a')), cx.mk_entry('stream', cx.mk_string(stream))])
}

// the values of the first `seq` entries of a stream at node `n`
fn (s &TxSim) values(n &TsNode, group string, stream string, seq i64) string {
	if seq < 1 {
		return ''
	}
	mut gs := n.gs
	mut gj := gs.journals[group] or { return '' }
	h := gj.attach() or { return '' }
	got := jrn_since([h, jrn_int(1), jrn_str(stream)]) or { return '' }
	mut out := []string{}
	for it in store_seq_items(got) {
		if out.len >= seq || !it.is_element() || it.element().name != 'entry' {
			continue
		}
		for c in it.element().items {
			if c.is_element() && c.element().name == 'event' {
				for ev in c.element().items {
					if ev.is_element() {
						out << ev.element().attr('v')
					}
				}
			}
		}
	}
	return out.join(' ')
}

// call sends a request to `group`'s leaseholder; the answer comes back on a
// later step through poll
fn (mut s TxSim) call(mut c TsClient, kind string, group string, req cx.Element, data []u8, floor GrpHlc) {
	c.call = TsCall{
		kind:  kind
		group: group
		req:   req
		data:  data
		floor: floor
	}
}

// poll advances the client's call: none while it waits
fn (mut s TxSim) poll(mut c TsClient) ?cx.Node {
	mut call := c.call or { return none }
	if call.node == 0 {
		lh := s.holder(call.group)
		if lh == 0 {
			return none
		}
		mut n := s.nodes[lh] or { return none }
		mut gs := n.gs
		match call.kind {
			'log' {
				if call.req.name == 'txn-intent' {
					// the anchor's leaseholder bounds S (§5.3), as sx_txn_locked does
					if r := gs.stage_refusal(call.req) {
						c.call = none
						return r
					}
				}
				mut h := n.host
				w := h.submit_opt(call.group, call.data, true, call.floor) or { return none }
				call.w = w
			}
			'read', 'check', 'push' {
				if !gs.txn_settled(call.group) {
					return none
				}
				if call.kind == 'read' {
					call.ans = gs.txn_read(call.group, call.req)
				} else if call.kind == 'check' {
					call.ans = gs.txn_check(call.group, call.req)
				} else {
					ans, abort := gs.txn_push_decide(call.group, call.req)
					call.ans = ans
					if abort.len > 0 {
						mut h := n.host
						call.w = h.submit_opt(call.group, abort, true, GrpHlc{}) or { return none }
						call.abort = true
					}
				}
			}
			else {}
		}
		call.node = lh
		call.boots = n.boots
		c.call = call
	}
	n := s.nodes[call.node] or { return none }
	if !n.up || n.boots != call.boots {
		// the node went down with the request: send it again
		call.node = 0
		c.call = call
		return none
	}
	if call.w != unsafe { nil } {
		mut w := call.w
		done, res, e := w.answer()
		if !done {
			return none
		}
		if e != '' {
			// the entry lost its index to another term: the call stays, sent
			// again to the group's leaseholder (every logged request is
			// idempotent), not dropped into a new attempt — a dropped
			// resolution left its intent behind (host-txn-bank seed 4211)
			call.node = 0
			call.w = unsafe { nil }
			c.call = call
			return cx.mk_element(ts_el('lost', {}))
		}
		c.call = none
		if call.abort {
			doc := cx.parse(res) or { cx.Document{} }
			if doc.elements.len == 1 && is_err_value(doc.elements[0]) {
				return cx.mk_element(ts_el('lost', {})) // a final status came first: push again
			}
			return call.ans
		}
		doc := cx.parse(res) or { return cx.mk_element(ts_el('lost', {})) }
		return if doc.elements.len > 0 { doc.elements[0] } else { cx.mk_element(ts_el('lost', {})) }
	}
	c.call = none
	return call.ans
}

fn ts_retry(r cx.Node) bool {
	return is_err_value(r) && render_canonical(r).contains('CXER5064')
}

fn ts_lost(r cx.Node) bool {
	return r.is_element() && r.element().name == 'lost'
}

fn (mut s TxSim) begin(mut c TsClient) {
	tr := c.todo[c.k]
	c.attempt++
	if c.attempt > s.max_retry {
		s.failf('client ${c.id} transfer ${c.k}: no commit in ${s.max_retry} attempts')
		return
	}
	mut any := u32(0)
	for id in s.ids {
		n := s.nodes[id] or { continue }
		if n.up {
			any = id
			break
		}
	}
	n := s.nodes[any] or { return }
	mut h := n.host
	mut ts := h.hlc_now()
	if ts.less(c.floor) {
		ts = c.floor
	}
	c.ts = ts
	c.commit = ts
	c.txn = '${c.id}x${c.k}x${c.attempt}x${s.rng.next() % 100000}'
	c.reads = []
	c.intents = []
	c.retry = ''
	c.vals = ['c${c.id}-${c.k}-d-${c.txn}', 'c${c.id}-${c.k}-c-${c.txn}']
	c.once = tr.sg != tr.dg && !c.staged
	c.one = c.once && !c.nostage
	c.stage = GrpHlc{
		wall: ts.wall + jrn_txn_stage_lead
	}
	c.fixed = 0
	c.carried = []
	if c.blind && c.once {
		// no read: straight to the intents
		c.phase = 'intent-src'
		s.intent(mut c, tr.sg, tr.src, c.vals[0], 0)
		return
	}
	c.phase = 'read-src'
	s.call(mut c, 'read', tr.sg, ts_el('txn-read', {
		'stream': tr.src
		'ts':     ts.str()
		'txn':    c.txn
	}), []u8{}, GrpHlc{})
}

// redo ends an attempt: drop its intents (by the record's final status),
// push a holder it met, and run again after a randomized backoff
fn (mut s TxSim) redo(mut c TsClient, r cx.Node, group string) {
	msg := render_canonical(r)
	if ft := grp_hlc_parse(jrn_txn_field(msg, 'ts')) {
		if c.floor.less(ft) {
			c.floor = ft
		}
	}
	if c.ts.less(c.commit) && c.floor.less(c.commit) {
		c.floor = c.commit
	}
	c.retry = if msg.contains('reason=push') { msg } else { '' }
	c.retry_g = group
	c.wait_till = s.t + i64(1 + s.rng.intn(if c.attempt < 6 { 5 << c.attempt } else { 320 })) * 1_000_000
	c.phase = if c.phase in ['pending', 'intent-src', 'intent-dst', 'refresh-src', 'refresh-dst', 'staging', 'committed'] {
		'abort'
	} else {
		'push'
	}
	if c.phase == 'abort' {
		tr := c.todo[c.k]
		s.call(mut c, 'log', tr.sg, cx.Element{}, '[txn-record group="${tr.sg}" txn="${c.txn}" status=aborted ts="${c.ts.str()}"]'.bytes(),
			GrpHlc{})
	} else {
		s.start_push(mut c)
	}
}

fn (mut s TxSim) start_push(mut c TsClient) {
	if c.retry == '' {
		c.phase = 'backoff'
		return
	}
	anchor := jrn_txn_field(c.retry, 'anchor')
	txn := jrn_txn_field(c.retry, 'txn')
	if anchor == '' || txn == '' {
		c.phase = 'backoff'
		return
	}
	c.phase = 'push'
	s.call(mut c, 'push', anchor, ts_el('txn-push', {
		'txn':       txn
		'intent-ts': jrn_txn_field(c.retry, 'ts')
	}), []u8{}, GrpHlc{})
}

fn (mut s TxSim) record_attempt(mut c TsClient) {
	tr := c.todo[c.k]
	mut rs := ''
	for r in c.reads {
		f := r.split_nth(' ', 3)
		rs += ' [r stream=${f[0]} vals="${if f.len > 2 { f[2] } else { '' }}"]'
	}
	s.attempts << '${c.txn}|${rs} [a stream=${tr.src} val=${c.vals[0]}] [a stream=${tr.dst} val=${c.vals[1]}]'
}

fn (mut s TxSim) client_step(mut c TsClient) {
	if !c.alive || s.fail != '' {
		return
	}
	s.owed_step(mut c)
	if !c.alive || c.k >= c.todo.len {
		return
	}
	if c.phase == '' {
		s.begin(mut c)
		return
	}
	if c.phase == 'backoff' {
		if s.t >= c.wait_till {
			s.begin(mut c)
		}
		return
	}
	if c.die_in != '' && c.phase == c.die_in && c.attempt == 1 && c.k == 0 {
		// abandoned: the client dies here, its transaction in flight
		c.alive = false
		s.record_attempt(mut c)
		s.unknown[c.txn] = true
		return
	}
	r := s.poll(mut c) or { return }
	if ts_lost(r) {
		// no answer: the same request again (every logged one is idempotent)
		mut call := c.call or {
			s.resend(mut c)
			return
		}
		call.node = 0
		c.call = call
		return
	}
	tr := c.todo[c.k]
	match c.phase {
		'read-src', 'read-dst', 'refresh-src', 'refresh-dst', 'srefresh-src', 'srefresh-dst' {
			if is_err_value(r) {
				if ts_retry(r) {
					s.redo(mut c, r, if c.phase.ends_with('src') { tr.sg } else { tr.dg })
					return
				}
				s.failf('client ${c.id} ${c.phase}: ${render_canonical(r)}')
				return
			}
			seq := r.element().attr('seq').i64()
			if c.phase.starts_with('srefresh') {
				// the reads again at S before the intents (§5.3 Commit in one
				// round trip)
				want := c.reads[if c.phase == 'srefresh-src' { 0 } else { 1 }].fields()[1].i64()
				if seq != want {
					s.redo(mut c, grp_txn_retry('refresh', c.stage.str(), 'a read changed before S'), tr.sg)
					return
				}
				if c.phase == 'srefresh-src' {
					c.phase = 'srefresh-dst'
					s.call(mut c, 'read', tr.dg, ts_el('txn-read', {
						'stream': tr.dst
						'ts':     c.stage.str()
						'txn':    c.txn
					}), []u8{}, GrpHlc{})
				} else {
					c.phase = 'intent-src'
					s.intent(mut c, tr.sg, tr.src, c.vals[0], 0)
				}
				return
			}
			if c.phase.starts_with('refresh') {
				want := c.reads[if c.phase == 'refresh-src' { 0 } else { 1 }].fields()[1].i64()
				if seq != want {
					s.redo(mut c, grp_txn_retry('refresh', c.commit.str(), 'a read changed'), tr.sg)
					return
				}
				if c.phase == 'refresh-src' {
					c.phase = 'refresh-dst'
					s.call(mut c, 'read', tr.dg, ts_el('txn-read', {
						'stream': tr.dst
						'ts':     c.commit.str()
						'txn':    c.txn
					}), []u8{}, GrpHlc{})
				} else {
					s.staging(mut c)
				}
				return
			}
			lh := s.holder(if c.phase == 'read-src' { tr.sg } else { tr.dg })
			n := s.nodes[lh] or { s.nodes[s.ids[0]] or { return } }
			stream := if c.phase == 'read-src' { tr.src } else { tr.dst }
			group := if c.phase == 'read-src' { tr.sg } else { tr.dg }
			c.reads << '${stream} ${seq} ${s.values(n, group, stream, seq)}'
			if c.phase == 'read-src' {
				c.phase = 'read-dst'
				s.call(mut c, 'read', tr.dg, ts_el('txn-read', {
					'stream': tr.dst
					'ts':     c.ts.str()
					'txn':    c.txn
				}), []u8{}, GrpHlc{})
			} else if c.one {
				c.phase = 'srefresh-src'
				s.call(mut c, 'read', tr.sg, ts_el('txn-read', {
					'stream': tr.src
					'ts':     c.stage.str()
					'txn':    c.txn
				}), []u8{}, GrpHlc{})
			} else if c.once {
				// no record before the intents
				c.phase = 'intent-src'
				s.intent(mut c, tr.sg, tr.src, c.vals[0], 0)
			} else {
				c.phase = 'pending'
				s.call(mut c, 'log', tr.sg, cx.Element{}, '[txn-record group="${tr.sg}" txn="${c.txn}" status=pending ts="${c.ts.str()}"]'.bytes(),
					GrpHlc{})
			}
		}
		'pending' {
			if is_err_value(r) {
				s.redo(mut c, r, tr.sg)
				return
			}
			c.phase = 'intent-src'
			s.intent(mut c, tr.sg, tr.src, c.vals[0], 0)
		}
		'intent-src', 'intent-dst' {
			if is_err_value(r) {
				if c.phase == 'intent-src' && c.one && render_canonical(r).contains('reason=stage') {
					// S refused: the anchor's intent again without it, the
					// transaction committed once per group
					c.one = false
					s.refused_s++
					s.intent(mut c, tr.sg, tr.src, c.vals[0], 0)
					return
				}
				s.redo(mut c, r, if c.phase == 'intent-src' { tr.sg } else { tr.dg })
				return
			}
			s.owed_settle(mut c)
			st := grp_hlc_parse(r.element().attr('ts')) or { c.ts }
			if c.commit.less(st) {
				c.commit = st
			}
			if r.element().items.filter(it.is_element() && it.element().name == 'entry').len == 1 {
				c.fixed++
			}
			g := if c.phase == 'intent-src' { tr.sg } else { tr.dg }
			stream := if c.phase == 'intent-src' { tr.src } else { tr.dst }
			c.intents << '[intent group="${g}" stream="${stream}" ts="${st.str()}"]'
			if c.phase == 'intent-src' {
				c.phase = 'intent-dst'
				s.intent(mut c, tr.dg, tr.dst, c.vals[1], 1)
				return
			}
			if c.one && !c.stage.less(c.commit) {
				if c.fixed == 2 {
					s.commit_at_s(mut c)
					return
				}
				// every intent at or below S, a receipt missing: committed at S
				// through the commit at the anchor
				c.commit = c.stage
			}
			if c.ts.less(c.commit) && c.reads.len > 0 {
				c.phase = 'refresh-src'
				s.call(mut c, 'read', tr.sg, ts_el('txn-read', {
					'stream': tr.src
					'ts':     c.commit.str()
					'txn':    c.txn
				}), []u8{}, GrpHlc{})
			} else {
				s.staging(mut c)
			}
		}
		'staging' {
			if is_err_value(r) {
				s.redo(mut c, r, tr.sg)
				return
			}
			c.phase = 'committed'
			s.call(mut c, 'log', tr.sg, cx.Element{}, '[txn-record group="${tr.sg}" txn="${c.txn}" status=committed ts="${c.commit.str()}"]'.bytes(),
				GrpHlc{})
		}
		'committed' {
			if is_err_value(r) && !render_canonical(r).contains('already committed') {
				s.redo(mut c, r, tr.sg)
				return
			}
			s.record_attempt(mut c)
			s.commits[c.txn] = true
			c.phase = 'resolve-dst'
			s.call(mut c, 'log', tr.dg, cx.Element{}, '[txn-resolve group="${tr.dg}" txn="${c.txn}" status=committed ts="${c.commit.str()}"]'.bytes(),
				c.commit)
		}
		'resolve-dst' {
			if c.once {
				// the anchor's intent was resolved with its commit
				c.committed++
				c.k++
				c.attempt = 0
				c.floor = GrpHlc{}
				c.phase = ''
				return
			}
			c.phase = 'resolve-src'
			s.call(mut c, 'log', tr.sg, cx.Element{}, '[txn-resolve group="${tr.sg}" txn="${c.txn}" status=committed ts="${c.commit.str()}"]'.bytes(),
				c.commit)
		}
		'resolve-src' {
			c.committed++
			c.k++
			c.attempt = 0
			c.floor = GrpHlc{}
			c.phase = ''
		}
		'abort' {
			// the record's first final status decides the intents
			mut status := 'aborted'
			mut ts := c.ts.str()
			if is_err_value(r) && render_canonical(r).contains('already committed') {
				status = 'committed'
				ts = c.commit.str()
				s.record_attempt(mut c)
				s.commits[c.txn] = true
			} else {
				s.record_attempt(mut c)
			}
			c.phase = 'abort-dst'
			c.intents = [status, ts]
			s.call(mut c, 'log', tr.dg, cx.Element{}, '[txn-resolve group="${tr.dg}" txn="${c.txn}" status=${status} ts="${ts}"]'.bytes(),
				grp_hlc_parse(ts) or { GrpHlc{} })
		}
		'abort-dst' {
			c.phase = 'abort-src'
			s.call(mut c, 'log', tr.sg, cx.Element{}, '[txn-resolve group="${tr.sg}" txn="${c.txn}" status=${c.intents[0]} ts="${c.intents[1]}"]'.bytes(),
				grp_hlc_parse(c.intents[1]) or { GrpHlc{} })
		}
		'abort-src' {
			if c.intents[0] == 'committed' {
				c.committed++
				c.k++
				c.attempt = 0
				c.floor = GrpHlc{}
				c.phase = ''
				return
			}
			s.start_push(mut c)
		}
		'push' {
			s.after_push(mut c, r)
		}
		'push-check', 'push-decide', 'push-resolve' {
			s.recover_step(mut c, r)
		}
		else {}
	}
}

fn (mut s TxSim) resend(mut c TsClient) {
	c.phase = 'backoff'
	c.wait_till = s.t + 5_000_000
}

fn (mut s TxSim) intent(mut c TsClient, group string, stream string, val string, n int) {
	ev := cx.mk_element(ts_el('mv', {
		'v': val
	}))
	tr := c.todo[c.k]
	mut extra := ''
	mut el := cx.Element{}
	if n == 0 && c.one {
		// the anchor's intent stages the record at S, listing both intents
		extra = 'stage="${c.stage.str()}" [intent group="${tr.sg}" stream="${tr.src}"] [intent group="${tr.dg}" stream="${tr.dst}"] '
		el = ts_el('txn-intent', {
			'stage': c.stage.str()
		})
	}
	// the owed resolutions a request to the group carries, applied first
	c.carried = []
	mut ofloor := GrpHlc{}
	for i, o in c.owed {
		if o.done || o.group != group || (o.after >= 0 && !c.owed[o.after].landed) {
			continue
		}
		extra += o.text + ' '
		c.carried << i
		if ofloor.less(o.ts) {
			ofloor = o.ts
		}
	}
	req := '[txn-intent group="${group}" txn="${c.txn}" anchor="${tr.sg}" n=${n} ${extra}[event::bytes 0x${sxj_image(ev)}] [attribution::bytes 0x${sxj_image(ts_attr(stream))}]]'
	mut floor := GrpHlc{}
	lh := s.holder(group)
	if lh != 0 {
		mut nd := s.nodes[lh] or { return }
		mut gs := nd.gs
		mut h := nd.host
		st := h.status(group) or { GroupStatus{} }
		floor = gs.write_floor(group, stream.bytes().hex(), st.term)
	}
	if floor.less(ofloor) {
		floor = ofloor
	}
	s.call(mut c, 'log', group, el, req.bytes(), floor)
}

// commit_at_s: every intent held at or below S, each answer carrying the
// entry its resolution applies — committed at S, answered now; the commit
// at the anchor and the other group's resolution are owed (§5.3)
fn (mut s TxSim) commit_at_s(mut c TsClient) {
	tr := c.todo[c.k]
	c.commit = c.stage
	s.record_attempt(mut c)
	s.commits[c.txn] = true
	s.one_rt++
	text := '[owed txn="${c.txn}" status=committed ts="${c.stage.str()}"]'
	first := c.owed.len
	c.owed << &TsOwed{
		group: tr.sg
		text:  text
		req:   '[txn-resolve group="${tr.sg}" txn="${c.txn}" status=committed ts="${c.stage.str()}" commit=true ${c.intents.join(' ')}]'.bytes()
		ts:    c.stage
		after: -1
		first: first
		since: s.t
		oc:    &TsClient{
			id: -c.id
		}
	}
	c.owed << &TsOwed{
		group: tr.dg
		text:  text
		req:   '[txn-resolve group="${tr.dg}" txn="${c.txn}" status=committed ts="${c.stage.str()}" early=true]'.bytes()
		ts:    c.stage
		after: -1
		first: first
		since: s.t
		oc:    &TsClient{
			id: -c.id
		}
	}
	// the other group's note goes once the anchor's has landed, carried
	c.owed << &TsOwed{
		group: tr.dg
		text:  '[forget txn="${c.txn}"]'
		ts:    GrpHlc{}
		after: first
		lazy:  true
		first: first
		since: s.t
		oc:    &TsClient{
			id: -c.id
		}
	}
	if c.die_in == 'owed' && c.k == 0 {
		// abandoned: dies with the answer, owing both resolutions
		c.alive = false
		s.owed_dead++
		return
	}
	c.committed++
	c.k++
	c.attempt = 0
	c.floor = GrpHlc{}
	c.phase = ''
}

// owed_settle: the owed resolutions the answered request carried landed
fn (mut s TxSim) owed_settle(mut c TsClient) {
	for i in c.carried {
		mut o := c.owed[i]
		o.done = true
		o.landed = true
		s.owed_landed(mut c, i)
	}
	c.carried = []
}

// owed_landed: host-txn-abandoned's clients that die once a resolution
// landed — the anchor's ('owed-anchor'), or the other group's ahead of the
// anchor's ('owed-other')
fn (mut s TxSim) owed_landed(mut c TsClient, i int) {
	o := c.owed[i]
	if o.lazy || !c.alive {
		return
	}
	if (c.die_in == 'owed-anchor' && o.first == i)
		|| (c.die_in == 'owed-other' && o.first != i && !c.owed[o.first].landed) {
		c.alive = false
		s.owed_dead++
	}
}

// owed_step sends, on its own, an owed resolution no request carried within
// the owed delay (10 ms), another group's once the anchor's landed; one whose
// anchor's never lands is left to the recovery
fn (mut s TxSim) owed_step(mut c TsClient) {
	for i in 0 .. c.owed.len {
		mut w := c.owed[i]
		if w.done {
			continue
		}
		if w.after >= 0 {
			a := c.owed[w.after]
			if !a.landed {
				if a.done {
					w.done = true
				}
				continue
			}
		}
		if w.lazy {
			continue
		}
		mut oc := w.oc
		if !w.sent {
			if s.t - w.since < 10_000_000 {
				continue
			}
			w.sent = true
			s.call(mut oc, 'log', w.group, cx.Element{}, w.req, w.ts)
		}
		r := s.poll(mut oc) or { continue }
		if ts_lost(r) {
			if _ := oc.call {
			} else {
				w.sent = false
			}
			continue
		}
		w.done = true
		w.landed = !is_err_value(r) || render_canonical(r).contains('already committed')
		if w.landed {
			s.owed_landed(mut c, i)
			if !c.alive {
				return
			}
		}
	}
}

fn (mut s TxSim) staging(mut c TsClient) {
	tr := c.todo[c.k]
	if c.once {
		// the commit at the anchor: the record committed and the anchor's
		// intent resolved in one entry, the other group's intent listed
		c.phase = 'committed'
		s.call(mut c, 'log', tr.sg, cx.Element{}, '[txn-resolve group="${tr.sg}" txn="${c.txn}" status=committed ts="${c.commit.str()}" commit=true ${c.intents.join(' ')}]'.bytes(),
			c.commit)
		return
	}
	c.phase = 'staging'
	s.call(mut c, 'log', tr.sg, cx.Element{}, '[txn-record group="${tr.sg}" txn="${c.txn}" status=staging ts="${c.commit.str()}" ${c.intents.join(' ')}]'.bytes(),
		GrpHlc{})
}

// after_push: a final holder's intent on the refusing group is resolved; an
// expired staging one is recovered; a live one is waited out
fn (mut s TxSim) after_push(mut c TsClient, r cx.Node) {
	if is_err_value(r) || !r.is_element() {
		c.phase = 'backoff'
		return
	}
	re := r.element()
	status := re.attr('status')
	txn := jrn_txn_field(c.retry, 'txn')
	if status in ['committed', 'aborted'] {
		// a final record: its intents in every group it lists and the one met,
		// the anchor's (with the record) last — as jrn_txn_push does
		anchor := jrn_txn_field(c.retry, 'anchor')
		mut groups := [anchor]
		for it in re.items {
			if it.is_element() {
				g := it.element().attr('group')
				if g != '' && g !in groups {
					groups << g
				}
			}
		}
		if c.retry_g !in groups {
			groups << c.retry_g
		}
		c.phase = 'push-resolve'
		c.intents = [status, re.attr('ts')]
		c.intents << groups
		s.resolve_next(mut c, txn)
		return
	}
	if status == 'staging' && re.attr('expired') == 'true' {
		// recovery: check every listed intent, then decide
		c.intents = ['check', re.attr('ts')]
		for it in re.items {
			if it.is_element() {
				ie := it.element()
				c.intents << '${ie.attr('group')} ${ie.attr('stream')}'
			}
		}
		s.recover_next(mut c, txn, 2, true)
		return
	}
	c.phase = 'backoff'
}

// recovery state in c.intents: [mode, ts, '<group> <stream>' …]; the
// position being checked rides in c.vals[0] during it
fn (mut s TxSim) recover_next(mut c TsClient, txn string, at int, held bool) {
	if !held || at >= c.intents.len {
		decided := if held { 'committed' } else { 'aborted' }
		anchor := jrn_txn_field(c.retry, 'anchor')
		c.phase = 'push-decide'
		c.intents[0] = decided
		s.call(mut c, 'log', anchor, cx.Element{}, '[txn-record group="${anchor}" txn="${txn}" status=${decided} ts="${c.intents[1]}"]'.bytes(),
			GrpHlc{})
		return
	}
	f := c.intents[at].split(' ')
	c.phase = 'push-check'
	c.vals = ['${at}', c.vals[1]]
	s.call(mut c, 'check', f[0], ts_el('txn-check', {
		'txn':    txn
		'stream': f[1]
		'ts':     c.intents[1]
	}), []u8{}, GrpHlc{})
}

fn (mut s TxSim) recover_step(mut c TsClient, r cx.Node) {
	txn := jrn_txn_field(c.retry, 'txn')
	match c.phase {
		'push-check' {
			at := c.vals[0].int()
			held := !is_err_value(r) && r.is_element() && r.element().attr('held') == 'true'
			s.recover_next(mut c, txn, at + 1, held)
		}
		'push-decide' {
			mut status := c.intents[0]
			if is_err_value(r) {
				m := render_canonical(r)
				status = if m.contains('already committed') {
					'committed'
				} else if m.contains('already aborted') {
					'aborted'
				} else {
					''
				}
			}
			if status == '' {
				c.phase = 'backoff'
				return
			}
			// resolve every listed group, the anchor last
			c.intents[0] = status
			c.phase = 'push-resolve'
			mut groups := []string{}
			for it in c.intents[2..] {
				g := it.all_before(' ')
				if g !in groups {
					groups << g
				}
			}
			c.intents = [status, c.intents[1]]
			c.intents << groups
			s.resolve_next(mut c, txn)
		}
		'push-resolve' {
			// the group just resolved leaves the list
			if c.intents.len > 2 {
				c.intents.pop()
			}
			if c.intents.len > 2 {
				s.resolve_next(mut c, txn)
			} else {
				c.phase = 'backoff'
			}
		}
		else {}
	}
}

fn (mut s TxSim) resolve_next(mut c TsClient, txn string) {
	g := c.intents.last()
	s.call(mut c, 'log', g, cx.Element{}, '[txn-resolve group="${g}" txn="${txn}" status=${c.intents[0]} ts="${c.intents[1]}"]'.bytes(),
		grp_hlc_parse(c.intents[1]) or { GrpHlc{} })
}

// ── the run's end: heal, settle, check ────────────────────────────────────

fn (mut s TxSim) heal_and_settle() {
	s.cut = map[u32]bool{}
	s.drop_ppm = 0
	for id in s.ids {
		s.start(id)
	}
	for _ in 0 .. 60_000 {
		s.step()
		if s.fail != '' {
			return
		}
		if s.clients.all(!it.alive || it.k >= it.todo.len) {
			break
		}
	}
	if s.fail == '' && !s.clients.all(!it.alive || it.k >= it.todo.len) {
		s.failf('the live clients did not finish their transfers')
	}
	// abandoned transactions: a pusher may not have met them — every intent
	// left behind is resolved by a sweep of pushes, as clients would
	s.run(3000)
	s.sweep()
}

// sweep pushes every intent still held on an account, as the next client to
// meet it would — a dead coordinator's staging record, or the other group's
// intent of one that died owing its resolution — until none is held (a live
// record is waited out)
fn (mut s TxSim) sweep() {
	mut accounts := [][]string{}
	for c in s.clients {
		for tr in c.todo {
			for pair in [[tr.sg, tr.src], [tr.dg, tr.dst]] {
				if pair !in accounts {
					accounts << pair
				}
			}
		}
	}
	for _ in 0 .. 200 {
		mut held := 0
		for pair in accounts {
			lh := s.holder(pair[0])
			mut n := s.nodes[lh] or { continue }
			mut gs := n.gs
			refusal := gs.read_refusal(pair[0], pair[1]) or { continue }
			held++
			mut sw := &TsClient{
				id:   0
				vals: ['', '']
			}
			sw.retry = render_canonical(refusal)
			sw.retry_g = pair[0]
			s.start_push(mut sw)
			for _ in 0 .. 5000 {
				if sw.phase == 'backoff' || s.fail != '' {
					break
				}
				s.step()
				r := s.poll(mut sw) or { continue }
				if ts_lost(r) {
					if _ := sw.call {
					} else {
						s.start_push(mut sw)
					}
					continue
				}
				if sw.phase == 'push' {
					s.after_push(mut sw, r)
				} else {
					s.recover_step(mut sw, r)
				}
			}
		}
		if held == 0 || s.fail != '' {
			return
		}
		s.run(100)
	}
	s.failf('an intent is still held after the sweep')
}

// verdict: whole transfers, and the history through tooling/txncheck.cx
fn (mut s TxSim) verdict() string {
	if s.fail != '' {
		return s.fail
	}
	// the final order of every account, at its group's leaseholder
	mut finals := []string{}
	mut all := ''
	for c in s.clients {
		for tr in c.todo {
			for pair in [[tr.sg, tr.src], [tr.dg, tr.dst]] {
				key := '${pair[0]}/${pair[1]}'
				if key in finals {
					continue
				}
				finals << key
				lh := s.holder(pair[0])
				n := s.nodes[lh] or { return 'no leaseholder of ${pair[0]} after healing' }
				vals := s.values(n, pair[0], pair[1], 1 << 30)
				all += ' [r stream=${pair[1]} vals="${vals}"]'
			}
		}
	}
	mut hist := '[history\n'
	for a in s.attempts {
		id := a.all_before('|')
		status := if id in s.commits {
			'ok'
		} else if id in s.unknown {
			'info'
		} else {
			'fail'
		}
		hist += '[txn id=${id} status=${status}${a.all_after('|')}]\n'
	}
	hist += '[txn id=final status=ok${all}]]\n'
	// whole transfers
	for a in s.attempts {
		id := a.all_before('|')
		d := all.contains('-d-${id} ') || all.contains('-d-${id}"')
		cr := all.contains('-c-${id} ') || all.contains('-c-${id}"')
		if d != cr {
			return 'transfer ${id} is not whole: debit ${d}, credit ${cr}'
		}
		if d && id !in s.commits && id !in s.unknown {
			return 'transfer ${id} appears although its attempt failed'
		}
	}
	dir := os.join_path(os.temp_dir(), 'cx_txsim_${os.getpid()}')
	os.mkdir_all(dir) or {}
	path := os.join_path(dir, 'h.cx')
	os.write_file(path, hist) or {}
	checker := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling', 'txncheck.cx'))
	r := os.execute('${testenv.cx_bin()} --data=${path} ${checker}')
	if !r.output.contains('ok=true') {
		return 'txncheck: ${r.output}'
	}
	return ''
}

fn ts_row(scenario string, seed u64, mut s TxSim, extra string) string {
	why := s.verdict()
	res := if why == '' { 'pass' } else { 'fail' }
	mut committed := 0
	for c in s.clients {
		committed += c.committed
	}
	return "[run part=sim scenario=${scenario} seed=${seed} groups=${s.groups.len} clients=${s.clients.len} attempts=${s.attempts.len} committed=${committed} kills=${s.kills} fenced-node-ms=${s.fences} one-rt=${s.one_rt} stage-refused=${s.refused_s} owed-dead=${s.owed_dead}${extra} result=${res} why='${why.replace("'", '"')}']"
}

// the accounts: two streams in every group; client k's transfers move
// between groups in turn
fn (mut s TxSim) add_clients(n int, transfers int) {
	for k in 0 .. n {
		mut c := &TsClient{
			id:    k + 1
			blind: k % 2 == 1
		}
		for i in 0 .. transfers {
			a := s.rng.intn(s.groups.len)
			mut b := s.rng.intn(s.groups.len)
			if b == a {
				b = (a + 1) % s.groups.len
			}
			c.todo << TsTransfer{
				sg:  s.groups[a]
				src: 'acct-${s.groups[a]}-${(i + k) % 2}'
				dg:  s.groups[b]
				dst: 'acct-${s.groups[b]}-${(i + k + 1) % 2}'
			}
		}
		s.clients << c
	}
}

// host-txn-bank: transfers across 2 to 5 groups under leaseholder kills,
// partitions and clock-rate skew
fn ts_bank(seed u64) string {
	mut s := ts_new(0x1820_0000 + seed, 2 + int(seed % 4))
	s.drop_ppm = 10_000
	s.add_clients(3, 4)
	s.run(1500)
	for _ in 0 .. 4 {
		if s.fail != '' {
			break
		}
		g := s.groups[s.rng.intn(s.groups.len)]
		h := s.holder(g)
		if h != 0 {
			if s.rng.intn(2) == 0 {
				s.kill(h)
				s.run(800)
				s.start(h)
			} else {
				s.cut[h] = true
				s.run(800)
				s.cut = map[u32]bool{}
			}
		}
		s.run(700)
	}
	s.heal_and_settle()
	return ts_row('host-txn-bank', seed, mut s, '')
}

// host-txn-offset-in-bound: every node's wall clock within ±0.4 x max-offset
// of real time (pairwise within 0.8 x): no node is fenced, and the history
// stays serializable
fn ts_offset(seed u64) string {
	mut s := ts_new(0x1821_0000 + seed, 2)
	bound := grp_max_offset_default * 2 / 5 - 20_000_000
	for id in s.ids {
		s.wall_off[id] = i64(s.rng.intn(int(2 * bound))) - bound
	}
	s.add_clients(3, 4)
	s.heal_and_settle()
	if s.fail == '' && s.fences > 0 {
		s.failf('a node within the bound was fenced (${s.fences} node-ms)')
	}
	return ts_row('host-txn-offset-in-bound', seed, mut s, '')
}

// host-txn-abandoned: clients die in their first transaction — two that
// commit through pending and staging, one with its record pending, one with
// it staging; two that commit once per group, one between its intents (no
// record), one with its commit at the anchor in flight; the others push them
// once their heartbeats (or, with no record, their intents' stamps) expire,
// recover them and finish
fn ts_abandoned(seed u64) string {
	mut s := ts_new(0x1822_0000 + seed, 2)
	s.add_clients(16, 3)
	s.clients[0].staged = true
	s.clients[0].die_in = 'intent-dst'
	s.clients[1].staged = true
	s.clients[1].die_in = 'committed'
	s.clients[2].blind = false
	s.clients[2].die_in = 'intent-dst'
	s.clients[3].nostage = true
	s.clients[3].die_in = 'intent-dst'
	s.clients[4].nostage = true
	s.clients[4].die_in = 'committed'
	s.clients[5].blind = true
	s.clients[5].die_in = 'owed'
	s.clients[6].blind = true
	s.clients[6].die_in = 'owed-anchor'
	s.clients[7].blind = true
	s.clients[7].die_in = 'owed-other'
	// the survivors write the streams the dead ones hold
	for i in 8 .. 16 {
		s.clients[i].todo[0] = s.clients[i - 8].todo[0]
	}
	for i in 5 .. 8 {
		s.clients[i].todo = [s.clients[i].todo[0]]
	}
	s.heal_and_settle()
	return ts_row('host-txn-abandoned', seed, mut s, '')
}

// host-txn-deadlock: two clients write two streams in opposite orders,
// again and again; one runs again each time, neither waits forever
fn ts_deadlock(seed u64) string {
	mut s := ts_new(0x1823_0000 + seed, 2)
	mut a := &TsClient{
		id: 1
	}
	mut b := &TsClient{
		id: 2
	}
	for _ in 0 .. 4 {
		a.todo << TsTransfer{
			sg:  'g1'
			src: 'x'
			dg:  'g2'
			dst: 'y'
		}
		b.todo << TsTransfer{
			sg:  'g2'
			src: 'y'
			dg:  'g1'
			dst: 'x'
		}
	}
	s.clients << a
	s.clients << b
	s.heal_and_settle()
	return ts_row('host-txn-deadlock', seed, mut s, '')
}

fn ts_env_int(name string, d int) int {
	v := os.getenv(name)
	return if v == '' { d } else { v.int() }
}

fn test_the_transaction_simulation() {
	on := os.getenv('CX_GROUP_FAULTS') != ''
	one := ts_env_int('CX_GROUP_FAULTS_SEED', 0)
	n := if on { ts_env_int('CX_GROUP_FAULTS_SEEDS', 100) } else { 2 }
	// CX_GROUP_FAULTS_SEED_FROM: seeds from..from+n-1 (a long run in chunks)
	from := ts_env_int('CX_GROUP_FAULTS_SEED_FROM', 1)
	seeds := if one > 0 { [u64(one)] } else { []u64{len: n, init: u64(index + from)} }
	only := os.getenv('CX_GROUP_FAULTS_SCENARIO')
	out_path := os.getenv('CX_GROUP_FAULTS_TXN_OUT')
	mut out := []string{}
	mut failed := 0
	for seed in seeds {
		mut rows := []string{}
		if only in ['', 'host-txn-bank'] {
			rows << ts_bank(seed)
		}
		if only in ['', 'host-txn-offset-in-bound'] {
			rows << ts_offset(seed)
		}
		if only in ['', 'host-txn-abandoned'] {
			rows << ts_abandoned(seed)
		}
		if only in ['', 'host-txn-deadlock'] {
			rows << ts_deadlock(seed)
		}
		for r in rows {
			println(r)
			out << r
			if r.contains(' result=fail ') {
				failed++
			}
		}
		if out_path != '' {
			os.write_file(out_path, out.join('\n') + '\n') or { panic('${out_path}: ${err.msg()}') }
		}
	}
	assert failed == 0, '${failed} run(s) failed; each row names its seed:\n${out.join('\n')}'
}
