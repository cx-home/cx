module store

// store_group_core.v — the replication group's consensus core (cx-private#784
// S2; distributed_store.md §5.2). A Raft-shaped state machine with no I/O, no
// clock and no threads of its own. The node that hosts a group feeds it the
// messages it receives (step) and its monotonic clock (tick), and after each
// call drains a GrpReady in this order:
//   1. persist the hard state (term, vote) and the new entries, cutting the
//      log at `truncate_from` first when it is set;
//   2. send the messages (a vote or an append response promises what step 1
//      made durable);
//   3. apply the committed entries, in index order;
//   4. a leader then calls persisted() with the last index it made durable,
//      which counts its own copy towards the quorum.
//
// What it decides:
// - terms and votes, with the log up-to-date rule at a vote, and elections
//   after a randomized timeout of silence (election_lo .. election_hi). An
//   election starts with a pre-vote that changes no one's term: only a node a
//   majority would elect raises the term, so a node cut off from the group,
//   or removed from it, never disrupts the voters when it comes back;
// - replication with the log-matching rule: a follower cuts an entry at an
//   index it holds with a different term, and every entry after it, before it
//   takes the leader's;
// - commit: an entry of the leader's own term is committed once a majority of
//   the voters hold it durably — a majority of BOTH configurations while a
//   membership change is joint;
// - the lease (check-quorum): the leader's lease runs from the send time of
//   the newest heartbeat round a majority acknowledged, for
//   lease * (1 - rho) / (1 + rho) on its own clock. A voter neither grants a
//   vote nor campaigns until `lease` has passed on its own clock since it last
//   heard from a leader (or since it started). With every clock's rate within
//   1 ± rho of real time, no voter can be elected while a lease may still
//   hold, and the clocks never need to agree;
// - joint consensus: a change of voters passes through the joint
//   configuration (old and new together) and then the new one alone;
// - snapshots and log truncation (cx-platform-store#18 window 3): the host
//   compacts the log below an index its state machine holds durably
//   (compact); a peer whose next entry is below the log's first one gets a
//   snapshot message instead — the host fills in the state machine's image
//   (snapshot_meta) — and installs it (GrpReady.snapshot) before it answers;
// - learners: they receive appends and snapshots, never vote, never campaign
//   and never count towards a quorum or the lease; a change of voters
//   promotes one only once it has caught up (within one append batch).
// - the fence (cx-platform-store#18 window 9; distributed_store.md §5.3): a
//   node the host's offset monitor fences (its wall clock past the declared
//   max-offset, store_group_clock.v) steps down and does not campaign or hold
//   a lease; it still votes and replicates.
//
// Ids are u32 and never 0 (0 means none). Times are nanoseconds on the
// node's own monotonic clock.

pub enum GrpRole {
	follower
	candidate
	leader
}

pub enum GrpEntryKind {
	data
	noop
	config
}

// GrpConf — the voters; while a change is joint, `incoming` holds the new
// voters and both sets must agree.
pub struct GrpConf {
pub mut:
	voters   []u32
	incoming []u32
	learners []u32 // replicated to, never voting (window 3)
}

pub fn (c GrpConf) is_joint() bool {
	return c.incoming.len > 0
}

pub fn (c GrpConf) has(id u32) bool {
	return id in c.voters || id in c.incoming
}

// replicas — every voter of either set and every learner, once each: whom a
// leader replicates to.
pub fn (c GrpConf) replicas() []u32 {
	mut out := c.members()
	for v in c.learners {
		if v !in out {
			out << v
		}
	}
	return out
}

// members — every voter of either set, once each.
pub fn (c GrpConf) members() []u32 {
	mut out := c.voters.clone()
	for v in c.incoming {
		if v !in out {
			out << v
		}
	}
	return out
}

fn grp_majority(set []u32, yes []u32) bool {
	if set.len == 0 {
		return true
	}
	mut n := 0
	for v in set {
		if v in yes {
			n++
		}
	}
	return 2 * n > set.len
}

// agrees — `yes` holds a majority of the voters, and of the incoming voters
// while joint.
fn (c GrpConf) agrees(yes []u32) bool {
	return grp_majority(c.voters, yes) && (c.incoming.len == 0 || grp_majority(c.incoming, yes))
}

// grp_quorum_index — the highest index a majority of `set` hold.
fn grp_quorum_index(set []u32, matched map[u32]u64) u64 {
	if set.len == 0 {
		return max_u64
	}
	mut v := []u64{cap: set.len}
	for p in set {
		v << matched[p]
	}
	v.sort(a > b)
	return v[set.len / 2]
}

pub struct GrpEntry {
pub:
	term  u64
	index u64
	kind  GrpEntryKind
	data  []u8
	conf  GrpConf
}

pub enum GrpMsgKind {
	prevote
	prevote_resp
	vote
	vote_resp
	append
	append_resp
	snapshot // prev_index/prev_term: the image's index and term; snap_conf, snap_data
	timeout_now // a leaseholder transfer (§5.2): campaign at once
}

pub struct GrpMsg {
pub mut:
	kind GrpMsgKind
	from u32
	to   u32
	term u64
	// vote: the candidate's last entry; vote_resp: granted
	last_index u64
	last_term  u64
	granted    bool
	// append (a heartbeat is an append with no entries)
	prev_index u64
	prev_term  u64
	entries    []GrpEntry
	commit     u64
	round      u64 // the leader's heartbeat round; the response echoes it
	// append_resp: ok, the follower's match, or on a refusal its last index
	ok    bool
	index u64
	// snapshot: the configuration at the image's index and the state machine's image
	snap_conf GrpConf
	snap_data []u8
	// vote: the candidate campaigns on a leaseholder transfer's timeout-now
	transfer bool
}

// GrpTermRun — the first index of a run of entries of one term.
pub struct GrpTermRun {
pub:
	index u64
	term  u64
}

// GrpFetch — a leader asks its host for the entries `from`..`upto` of its
// released prefix for peer `to` (send_fetched sends them).
pub struct GrpFetch {
pub:
	to   u32
	from u64
	upto u64
}

// GrpSnapshot — a state machine image at `index` (whose entry had `term`),
// with the configuration in effect there: what a follower installs.
pub struct GrpSnapshot {
pub:
	index u64
	term  u64
	conf  GrpConf
	data  []u8
	// the newest group protocol version a [group-version] entry at or below
	// index recorded (0 for none; distributed_store.md §5.2 Mixed versions)
	version u32
}

// GrpHard — the state a node persists before it answers.
pub struct GrpHard {
pub mut:
	term u64
	vote u32
}

pub struct GrpReady {
pub mut:
	hard_changed  bool
	hard          GrpHard
	truncate_from u64 // 0: none; else drop every persisted entry at or past it first
	// a snapshot to install (persist, give the state machine its image) before
	// the entries and the messages; the log then starts after its index
	snapshot ?GrpSnapshot
	// the log was compacted through this index (its term and configuration;
	// no data): the host records the cut
	compacted ?GrpSnapshot
	entries   []GrpEntry
	// the released entries a peer needs, for the host to read back (snap_disk)
	fetch []GrpFetch
	msgs          []GrpMsg
	committed     []GrpEntry
}

pub fn (r GrpReady) empty() bool {
	return !r.hard_changed && r.truncate_from == 0 && r.entries.len == 0 && r.msgs.len == 0
		&& r.committed.len == 0 && r.snapshot == none && r.compacted == none && r.fetch.len == 0
}

// GrpCfg — the timing settings, per cluster (§5.2: lease 500 ms, heartbeats
// every 100 ms, elections after a randomized 300-450 ms) and the clock-rate
// bound rho in parts per million.
pub struct GrpCfg {
pub:
	election_lo i64 = 300 * 1_000_000
	election_hi i64 = 450 * 1_000_000
	heartbeat   i64 = 100 * 1_000_000
	lease       i64 = 500 * 1_000_000
	rho_ppm     i64 = 10_000
	max_batch   int = 256 // entries per append message
}

// lease_hold — how long the leader trusts a round a majority acknowledged,
// on its own clock: lease * (1 - rho) / (1 + rho).
fn (c GrpCfg) lease_hold() i64 {
	return c.lease * (1_000_000 - c.rho_ppm) / (1_000_000 + c.rho_ppm)
}

@[heap]
pub struct GrpNode {
pub:
	id u32
mut:
	cfg      GrpCfg
	role     GrpRole
	term     u64
	vote     u32
	log      []GrpEntry // log[i] holds index snap_index + i + 1
	// the log's compacted prefix: the last index it covers, that entry's term,
	// and the configuration in effect there
	snap_index u64
	snap_term  u64
	snap_conf  GrpConf
	snap_version u32 // the version the compacted prefix recorded (§5.2 Mixed versions)
	// the prefix through snap_index is on the host's group log, let go from
	// memory (release, distributed_store.md §5.2 The resident log) rather than
	// an image: a peer that needs it is sent its entries read back from the log
	// (GrpReady.fetch), and `runs` names its terms (each run's first index and
	// term, ascending)
	snap_disk bool
	runs      []GrpTermRun
	// an image this follower needs is being taken off its host's drainer
	// (cx-private#2073): an image message is answered, not stepped
	taking bool
	// the resident entries' data bytes
	res_bytes i64
	// per peer, the first index of a fetch asked for and not yet sent
	fetching map[u32]u64
	commit   u64
	applied  u64
	conf     GrpConf // the newest configuration in the log, committed or not
	boot     GrpConf // the configuration before the log's first config entry
	contact  i64     // a leader: the newest send time a majority acknowledged
	leader   u32
	now      i64
	elect_at i64
	heard_at i64 // the last time a leader was heard (the vote refusal window)
	rng      u64
	// candidate, and a follower's pre-vote for prevote_term
	votes        map[u32]bool
	prevoting    bool
	prevote_at   i64 // when this node's current pre-vote round began
	prevote_term u64
	prevotes     map[u32]bool
	// leader
	next        map[u32]u64
	matched     map[u32]u64
	round       u64
	round_sent  map[u64]i64
	acked_round map[u32]u64
	lease_until i64
	hb_at       i64
	ready       GrpReady
	// the host's offset monitor fenced this node (distributed_store.md §5.3):
	// it neither leads, nor campaigns, nor holds a lease, and keeps voting
	fenced bool
	// a leaseholder transfer in progress (§5.2): its target and its start
	transfer_to u32
	transfer_at i64
	// the last transfer started here was abandoned (it is cleared by the next)
	transfer_failed bool
	// a candidate: its campaign answers a transfer's timeout-now, sent at
	// campaign_at (its vote requests' send time, the start of the lease the
	// votes grant)
	transfer_campaign bool
	campaign_at       i64
}

// grp_node_open — a node restored from what it persisted: its hard state, its
// log and how far its state machine has applied. `boot_conf` is the group's
// configuration before any config entry (the voters it was created with).
pub fn grp_node_open(id u32, boot_conf GrpConf, cfg GrpCfg, seed u64, now i64, hard GrpHard, log []GrpEntry, applied u64) &GrpNode {
	return grp_node_open_snap(id, boot_conf, cfg, seed, now, hard, GrpSnapshot{ conf: boot_conf },
		log, applied)
}

// grp_node_open_snap — grp_node_open with the log's compacted prefix `snap`
// (its index, term and configuration; index 0 for none): `log` holds the
// entries after it, and `applied` is at least its index.
pub fn grp_node_open_snap(id u32, boot_conf GrpConf, cfg GrpCfg, seed u64, now i64, hard GrpHard, snap GrpSnapshot, log []GrpEntry, applied u64) &GrpNode {
	base := if applied > snap.index { applied } else { snap.index }
	mut n := &GrpNode{
		id:         id
		cfg:        cfg
		role:       .follower
		term:       hard.term
		vote:       hard.vote
		log:        log.filter(it.index > snap.index)
		snap_index: snap.index
		snap_term:  snap.term
		snap_conf:  if snap.index == 0 { boot_conf } else { snap.conf }
		snap_version: snap.version
		commit:     base
		applied:    base
		conf:       boot_conf
		boot:       boot_conf
		now:        now
		heard_at:   now // a restarted voter may have acknowledged a lease just before it stopped
		rng:        seed | 1
	}
	n.conf = n.conf_of_log(boot_conf)
	n.count_bytes()
	n.reset_election()
	return n
}

pub fn (n &GrpNode) role() GrpRole {
	return n.role
}

pub fn (n &GrpNode) term() u64 {
	return n.term
}

// leader — the leader a client is sent to: the target while a leaseholder
// transfer is in progress (§5.2), and the target itself while it campaigns on
// the transfer's timeout-now; 0 for none known.
pub fn (n &GrpNode) leader() u32 {
	if n.transfer_to != 0 {
		return n.transfer_to
	}
	if n.role == .candidate && n.transfer_campaign {
		return n.id
	}
	return n.leader
}

// transfer_campaigning — this node campaigns on a leaseholder transfer's
// timeout-now (§5.2): it will hold the lease in the step it wins
pub fn (n &GrpNode) transfer_campaigning() bool {
	return n.role == .candidate && n.transfer_campaign
}

pub fn (n &GrpNode) commit_index() u64 {
	return n.commit
}

pub fn (n &GrpNode) last_index() u64 {
	return n.snap_index + u64(n.log.len)
}

// first_index — the oldest entry the log still holds (snap_index + 1).
pub fn (n &GrpNode) first_index() u64 {
	return n.snap_index + 1
}

pub fn (n &GrpNode) conf() GrpConf {
	return n.conf
}

pub fn (n &GrpNode) entry(index u64) ?GrpEntry {
	if index <= n.snap_index || index > n.last_index() {
		return none
	}
	return n.log[int(index - n.snap_index) - 1]
}

// holds_lease — the leader may take appends and serve linearizable reads.
pub fn (n &GrpNode) holds_lease() bool {
	return n.role == .leader && !n.fenced && n.transfer_to == 0 && n.now < n.lease_until
}

// lease_left answers how long the node's lease still holds by its own clock
// (ns), 0 when it holds none
pub fn (n &GrpNode) lease_left() i64 {
	return if n.holds_lease() { n.lease_until - n.now } else { 0 }
}

// transfer starts moving the lease to voter `to` (§5.2 Leaseholder
// transfer): the leader takes no more appends and gives up its lease now,
// and sends `to` a timeout-now once `to` holds its whole log.
pub fn (mut n GrpNode) transfer(to u32) ! {
	if n.role != .leader {
		return error('not-leaseholder ${n.leader}')
	}
	if to == n.id || to !in n.conf.voters || n.conf.is_joint() {
		return error('transfer: ${to} is not another voter of a settled configuration')
	}
	if n.transfer_to != 0 {
		return error('transfer: one to ${n.transfer_to} is in progress')
	}
	n.transfer_to = to
	n.transfer_at = n.now
	n.transfer_failed = false
	n.lease_until = 0
	n.transfer_step()
}

// record_conf appends a configuration entry that changes nothing and
// carries `data` (§5.2 Mixed versions: the group's version); at the
// leaseholder of a settled configuration with no change pending.
pub fn (mut n GrpNode) record_conf(data []u8) !u64 {
	if !n.holds_lease() {
		return error('not-leaseholder')
	}
	if n.conf.is_joint() || n.pending_conf() {
		return error('a membership change is in progress')
	}
	e := n.append_local(.config, data, n.conf)
	return e.index
}

// has_pending_conf — a configuration entry is in the log past the commit index
pub fn (n &GrpNode) has_pending_conf() bool {
	return n.pending_conf()
}

// transferring answers the target of the transfer in progress, or 0.
pub fn (n &GrpNode) transferring() u32 {
	return n.transfer_to
}

// transfer_abandoned — the last transfer started at this node did not
// complete within an election timeout, and the node stepped down.
pub fn (n &GrpNode) transfer_abandoned() bool {
	return n.transfer_failed
}

// transfer_step sends the target its catch-up, or, once it holds the whole
// log, the timeout-now.
fn (mut n GrpNode) transfer_step() {
	if n.transfer_to == 0 || n.role != .leader {
		return
	}
	if n.matched[n.transfer_to] >= n.last_index() {
		n.send(GrpMsg{
			kind: .timeout_now
			to:   n.transfer_to
		})
	} else {
		n.send_append(n.transfer_to)
	}
}

// set_fenced — the host's offset monitor fences the node, or lifts the fence
// (cx-platform-store#18 window 9; distributed_store.md §5.3). A fenced node
// steps down from leadership (giving up its lease) and does not campaign; it
// still votes and replicates, so the group keeps its quorum. Stepping down
// and not campaigning are always safe: the lease rule still keeps every other
// voter from being elected while this node's lease may hold.
pub fn (mut n GrpNode) set_fenced(f bool) {
	n.fenced = f
	if f && n.role != .follower {
		n.become_follower(n.term, 0)
	}
}

// read_index — the read barrier of a linearizable read at the leaseholder
// (§5.2 Reads): the commit index, once this leader holds its lease and has
// committed an entry of its own term (its no-op), so that the index covers
// every append any leader acknowledged before now. A read served from the
// state machine once it has applied through this index is linearizable: the
// lease rules out a newer leader at this instant, and every entry up to the
// index is committed.
pub fn (n &GrpNode) read_index() !u64 {
	if !n.holds_lease() {
		return error('not-leaseholder')
	}
	if n.term_at(n.commit) != n.term {
		return error('not-ready: no entry of term ${n.term} has committed yet')
	}
	return n.commit
}

fn (n &GrpNode) term_at(index u64) u64 {
	if index == n.snap_index {
		return n.snap_term
	}
	if index < n.snap_index && n.snap_disk {
		return n.run_term(index)
	}
	if index < n.snap_index || index > n.last_index() {
		return 0
	}
	return n.log[int(index - n.snap_index) - 1].term
}

fn (n &GrpNode) last_term() u64 {
	return n.term_at(n.last_index())
}

// conf_at — the configuration in effect at `index` (snap_index <= index <=
// last): the newest config entry at or before it, else the snapshot's.
fn (n &GrpNode) conf_at(index u64) GrpConf {
	for i := int(index - n.snap_index) - 1; i >= 0; i-- {
		if n.log[i].kind == .config {
			return n.log[i].conf
		}
	}
	return n.snap_conf
}

// snapshot_meta — the term and configuration at `index`, for the host's image
// of its state machine there: none unless snap_index <= index <= commit.
pub fn (n &GrpNode) snapshot_meta(index u64) ?(u64, GrpConf) {
	if index < n.snap_index || index > n.commit {
		return none
	}
	return n.term_at(index), n.conf_at(index)
}

// version_at — the newest group protocol version a [group-version] entry at or
// below `index` records, or the compacted prefix's (0 for none; §5.2 Mixed
// versions)
pub fn (n &GrpNode) version_at(index u64) u32 {
	mut v := n.snap_version
	for e in n.log {
		if e.index > index {
			break
		}
		if e.kind == .config {
			if x := grp_version_of(e.data) {
				if x > v {
					v = x
				}
			}
		}
	}
	return v
}

// records_version_past — the log holds a [group-version] entry past `index`
pub fn (n &GrpNode) records_version_past(index u64) bool {
	for e in n.log {
		if e.index > index && e.kind == .config {
			if _ := grp_version_of(e.data) {
				return true
			}
		}
	}
	return false
}

// compact drops the log through `index`, which the host's state machine holds
// durably (index <= applied). The host records the cut (GrpReady.compacted).
pub fn (mut n GrpNode) compact(index u64) ! {
	if index <= n.snap_index {
		return
	}
	if index > n.applied || index > n.last_index() {
		return error('compact ${index}: applied is ${n.applied}, the log ends at ${n.last_index()}')
	}
	term := n.term_at(index)
	conf := n.conf_at(index)
	version := n.version_at(index)
	n.log = n.log[int(index - n.snap_index)..].clone()
	n.snap_index = index
	n.snap_term = term
	n.snap_conf = conf
	n.snap_version = version
	// an image stands for the prefix now: it is no longer read back from the log
	n.snap_disk = false
	n.runs = []GrpTermRun{}
	n.count_bytes()
	n.ready.compacted = GrpSnapshot{
		index: index
		term:  term
		conf:  conf
		version: version
	}
}

// compact_keep answers how far the leader compacts its log when the state
// machine would let it go through `index` (cx-private#2060): no further than
// the match of a voter or learner that is behind it, while the log still
// holds every entry since that match and the resident entries' data is at
// most `budget` bytes. Such a peer is sent those entries, not an image: an
// image install takes each missing entry from the leader, two round trips an
// entry, and at 10 M a peer a few thousand entries behind never finished
// one before the leader had moved past the next. A peer farther behind (its
// match below the log's first entry, or more than `budget` bytes to keep) is
// sent an image as before. A follower compacts through `index`.
pub fn (n &GrpNode) compact_keep(index u64, budget i64) u64 {
	if n.role != .leader || n.res_bytes > budget {
		return index
	}
	mut cut := index
	mut peers := n.conf.members()
	for l in n.conf.learners {
		if l !in peers {
			peers << l
		}
	}
	for p in peers {
		if p == n.id {
			continue
		}
		m := n.matched[p] or { 0 }
		if m < n.snap_index || m >= cut {
			continue
		}
		cut = m
	}
	return cut
}

// count_bytes sums the resident entries' data (after a cut, an image or a
// release; append and append-from-leader add their own).
fn (mut n GrpNode) count_bytes() {
	mut b := i64(0)
	for e in n.log {
		b += e.data.len
	}
	n.res_bytes = b
}

// run_term — the term of released entry `index` (snap_disk, index below
// snap_index): the run it falls in; 0 for none.
fn (n &GrpNode) run_term(index u64) u64 {
	return grp_runs_term(n.runs, index)
}

// grp_runs_term — the term `runs` names for `index` (0 for none)
fn grp_runs_term(runs []GrpTermRun, index u64) u64 {
	mut lo := 0
	mut hi := runs.len - 1
	mut t := u64(0)
	for lo <= hi {
		mid := (lo + hi) / 2
		if runs[mid].index <= index {
			t = runs[mid].term
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return t
}

// release lets the log's prefix through `index` go from memory
// (distributed_store.md §5.2 The resident log): the host's group log keeps
// every entry, so nothing is cut there and no image stands for it. `index`
// is at most applied; the prefix's terms stay (runs), and a peer that needs
// one of its entries is sent it read back from the log (GrpReady.fetch).
pub fn (mut n GrpNode) release(index u64) ! {
	if index <= n.snap_index {
		return
	}
	if index > n.applied || index > n.last_index() {
		return error('release ${index}: applied is ${n.applied}, the log ends at ${n.last_index()}')
	}
	if n.snap_index > 0 && !n.snap_disk {
		// an image stands for the prefix (compacted or installed): the log no
		// longer holds the entries below it, so none is released past it
		return
	}
	for e in n.log {
		if e.index > index {
			break
		}
		if n.runs.len == 0 || n.runs.last().term != e.term {
			n.runs << GrpTermRun{
				index: e.index
				term:  e.term
			}
		}
	}
	term := n.term_at(index)
	conf := n.conf_at(index)
	version := n.version_at(index)
	n.log = n.log[int(index - n.snap_index)..].clone()
	n.snap_index = index
	n.snap_term = term
	n.snap_conf = conf
	n.snap_version = version
	n.snap_disk = true
	n.count_bytes()
}

// release_tail releases the prefix past what the node keeps resident: the
// newest `keep` entries and at most `budget` bytes of their data, never past `applied` (the host's state machine). It
// waits until the log holds twice either, so each release copies the tail
// once per `keep` entries.
pub fn (mut n GrpNode) release_tail(applied u64, keep int, budget i64) {
	if n.log.len <= 2 * keep && n.res_bytes <= 2 * budget {
		return
	}
	mut upto := if applied < n.applied { applied } else { n.applied }
	if upto > n.last_index() {
		upto = n.last_index()
	}
	// the newest entries within keep and budget stay
	mut kept := 0
	mut bytes := i64(0)
	mut i := n.log.len - 1
	for i >= 0 && kept < keep && bytes + n.log[i].data.len <= budget {
		bytes += n.log[i].data.len
		kept++
		i--
	}
	cut := n.snap_index + u64(n.log.len - kept)
	if cut < upto {
		upto = cut
	}
	n.release(upto) or {}
}

// released — the prefix through snap_index is on the host's log, not an image
pub fn (n &GrpNode) released() bool {
	return n.snap_disk
}

// send_fetched sends peer `p` the released entries `ents` (from its next
// index on) that its host read back from the log for a fetch.
pub fn (mut n GrpNode) send_fetched(p u32, ents []GrpEntry) {
	if n.role != .leader || ents.len == 0 {
		n.fetching.delete(p)
		return
	}
	from := ents[0].index
	n.fetching.delete(p)
	if n.next[p] != from {
		return
	}
	n.send(GrpMsg{
		kind:       .append
		to:         p
		prev_index: from - 1
		prev_term:  n.term_at(from - 1)
		entries:    ents
		commit:     n.commit
		round:      n.round
	})
}

fn (mut n GrpNode) rand_in(lo i64, hi i64) i64 {
	// xorshift64: deterministic per seed, so a simulation replays exactly
	mut x := n.rng
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	n.rng = x
	if hi <= lo {
		return lo
	}
	return lo + i64(x % u64(hi - lo))
}

fn (mut n GrpNode) reset_election() {
	n.elect_at = n.now + n.rand_in(n.cfg.election_lo, n.cfg.election_hi)
}

// conf_of_log — the newest config entry's configuration, else the boot one.
fn (n &GrpNode) conf_of_log(boot GrpConf) GrpConf {
	for i := n.log.len - 1; i >= 0; i-- {
		if n.log[i].kind == .config {
			return n.log[i].conf
		}
	}
	return if n.snap_index > 0 { n.snap_conf } else { boot }
}

fn (mut n GrpNode) set_hard(term u64, vote u32) {
	if term != n.term || vote != n.vote {
		n.term = term
		n.vote = vote
		n.ready.hard_changed = true
		n.ready.hard = GrpHard{
			term: term
			vote: vote
		}
	}
}

fn (mut n GrpNode) send(m GrpMsg) {
	mut out := m
	out.from = n.id
	out.term = n.term
	n.ready.msgs << out
}

fn (mut n GrpNode) become_follower(term u64, leader u32) {
	if term > n.term {
		n.set_hard(term, 0)
	}
	n.transfer_to = 0
	n.transfer_campaign = false
	n.role = .follower
	n.leader = leader
	n.lease_until = 0
	n.votes = map[u32]bool{}
	n.prevoting = false
	n.fetching = map[u32]u64{}
	n.reset_election()
}

fn (mut n GrpNode) append_local(kind GrpEntryKind, data []u8, conf GrpConf) GrpEntry {
	e := GrpEntry{
		term:  n.term
		index: n.last_index() + 1
		kind:  kind
		data:  data
		conf:  conf
	}
	n.log << e
	n.res_bytes += e.data.len
	n.ready.entries << e
	if kind == .config {
		n.conf = conf
	}
	return e
}

fn (mut n GrpNode) become_leader() {
	if n.fenced {
		// an election this node started before its fence: it does not lead
		n.become_follower(n.term, 0)
		return
	}
	n.role = .leader
	n.leader = n.id
	n.transfer_to = 0
	n.next = map[u32]u64{}
	n.fetching = map[u32]u64{}
	n.matched = map[u32]u64{}
	n.acked_round = map[u32]u64{}
	n.round_sent = map[u64]i64{}
	n.lease_until = 0
	n.contact = n.now
	if n.transfer_campaign {
		// elected on a transfer's timeout-now (§5.2 Leaseholder transfer): the
		// majority that granted the votes acknowledged the lease from their send
		// time, as a heartbeat round would — each such voter starts its lease
		// wait over as it grants, and the old leaseholder gave its lease up
		// before the timeout-now. So the target takes appends at once.
		n.lease_until = n.campaign_at + n.cfg.lease_hold()
		n.contact = n.campaign_at
		n.transfer_campaign = false
	}
	last := n.last_index()
	for p in n.conf.replicas() {
		n.next[p] = last + 1
		n.matched[p] = 0
	}
	// a no-op of the new term commits every earlier entry with it
	n.append_local(.noop, []u8{}, GrpConf{})
	n.heartbeat_round()
}

fn grp_yes(m map[u32]bool) []u32 {
	mut out := []u32{}
	for k, v in m {
		if v {
			out << k
		}
	}
	return out
}

fn (n &GrpNode) voted() []u32 {
	return grp_yes(n.votes)
}

// pre_campaign asks whether a majority would elect this node at the next
// term, changing no one's term or vote.
fn (mut n GrpNode) pre_campaign() {
	if !n.conf.has(n.id) || n.fenced {
		n.reset_election()
		return
	}
	n.prevoting = true
	n.prevote_at = n.now
	n.prevote_term = n.term + 1
	n.prevotes = map[u32]bool{}
	n.prevotes[n.id] = true
	n.reset_election()
	if n.conf.agrees(grp_yes(n.prevotes)) {
		n.campaign()
		return
	}
	for p in n.conf.members() {
		if p != n.id {
			n.ready.msgs << GrpMsg{
				kind:       .prevote
				from:       n.id
				to:         p
				term:       n.prevote_term
				last_index: n.last_index()
				last_term:  n.last_term()
			}
		}
	}
}

fn (n &GrpNode) up_to_date(m GrpMsg) bool {
	return m.last_term > n.last_term() || (m.last_term == n.last_term()
		&& m.last_index >= n.last_index())
}

fn (mut n GrpNode) on_prevote(m GrpMsg) {
	// two voters asking at once both granted each other and both campaigned:
	// a split vote and another half election timeout (the failover's tail past
	// 1 s, store#18). A voter that is asking itself, with a log at least as
	// new as the asker's, grants only a lower id; the lower id wins the round.
	// A refusal is always safe here: the pre-vote changes no term or vote.
	asker_newer := m.last_term > n.last_term() || (m.last_term == n.last_term()
		&& m.last_index > n.last_index())
	// Only while its own round is fresh: a voter whose round went unanswered
	// (refused, or a majority unreachable) keeps the flag until its next one,
	// and refusing every higher id meanwhile kept a group from electing anyone
	// (host-learner seeds 62 and 179, a voter promoted while the leaseholder
	// was killed)
	yields := n.prevoting && n.now - n.prevote_at < n.cfg.election_lo && !asker_newer
		&& n.id < m.from
	granted := m.term > n.term && n.role != .leader && n.now - n.heard_at >= n.cfg.lease
		&& n.up_to_date(m) && !yields
	// a refusal only because a lease this node acknowledged may still hold
	// says when that ends on this node's clock (index, ns): the candidate asks
	// again then, not a whole election timeout later (the failover's tail)
	wait := if !granted && m.term > n.term && n.role != .leader && n.up_to_date(m)
		&& n.now - n.heard_at < n.cfg.lease {
		n.cfg.lease - (n.now - n.heard_at)
	} else {
		i64(0)
	}
	n.ready.msgs << GrpMsg{
		kind:    .prevote_resp
		from:    n.id
		to:      m.from
		term:    m.term
		granted: granted
		index:   u64(wait)
	}
}

fn (mut n GrpNode) on_prevote_resp(m GrpMsg) {
	if !n.prevoting || n.role != .follower || m.term != n.prevote_term {
		return
	}
	if !m.granted {
		if m.index > 0 {
			// ask again once the voter's lease window has passed: its wait, with
			// the clock-rate bound on both clocks and the election spread as
			// jitter (candidates told the same wait must not collide)
			w := i64(m.index)
			at := n.now + w + w * 2 * n.cfg.rho_ppm / 1_000_000 + n.rand_in(1_000_000, n.cfg.election_hi - n.cfg.election_lo)
			if at < n.elect_at {
				n.elect_at = at
			}
		}
		return
	}
	n.prevotes[m.from] = true
	if n.conf.agrees(grp_yes(n.prevotes)) {
		n.prevoting = false
		n.campaign()
	}
}

fn (mut n GrpNode) campaign() {
	n.campaign_opt(false)
}

// campaign_opt — a campaign; on a transfer's timeout-now its vote requests
// say so, and a voter grants them by the log up-to-date rule alone (§5.2).
fn (mut n GrpNode) campaign_opt(transfer bool) {
	if !n.conf.has(n.id) || n.fenced {
		n.reset_election()
		return
	}
	n.role = .candidate
	n.leader = 0
	n.prevoting = false
	n.transfer_campaign = transfer
	n.campaign_at = n.now
	n.set_hard(n.term + 1, n.id)
	n.votes = map[u32]bool{}
	n.votes[n.id] = true
	// a split vote is retried after half an election timeout: the lease rule,
	// not the timeout, keeps a candidate from disrupting a live leaseholder
	n.elect_at = n.now + n.rand_in(n.cfg.election_lo / 2, n.cfg.election_hi / 2)
	if n.conf.agrees(n.voted()) {
		n.become_leader()
		return
	}
	for p in n.conf.members() {
		if p != n.id {
			n.send(GrpMsg{
				kind:       .vote
				to:         p
				last_index: n.last_index()
				last_term:  n.last_term()
				transfer:   transfer
			})
		}
	}
}

// tick advances the node's clock: a follower or candidate campaigns after
// its election timeout; a leader sends its heartbeat round, and steps down
// once no majority has answered for a whole lease past its last one.
pub fn (mut n GrpNode) tick(now i64) {
	n.now = now
	match n.role {
		.leader {
			if n.transfer_to != 0 && now - n.transfer_at > n.cfg.election_hi {
				// a transfer that did not complete within an election timeout is
				// abandoned and the leader steps down: a lease it renewed in this
				// term could overlap one the target wins by a late vote request
				// that skipped the lease wait. The group elects as usual.
				n.become_follower(n.term, 0)
				n.transfer_failed = true
				return
			}
			if now >= n.hb_at {
				n.heartbeat_round()
			}
			n.update_lease()
			if now - n.contact >= n.cfg.lease + n.cfg.election_hi {
				// no majority has answered for a lease and an election timeout
				n.become_follower(n.term, 0)
			}
		}
		else {
			if now >= n.elect_at {
				if now - n.heard_at < n.cfg.lease {
					// a lease this node acknowledged may still hold: its own
					// vote must not elect anyone before it lapses
					n.elect_at = n.heard_at + n.cfg.lease + n.rand_in(0, n.cfg.election_hi -
						n.cfg.election_lo)
				} else {
					// a candidate whose election did not finish asks again through
					// the pre-vote, so a node that cannot win (a stale log) never
					// raises the term over and over and keeps resetting the timer
					// of the one that can
					n.role = .follower
					n.pre_campaign()
				}
			}
		}
	}
}

fn (mut n GrpNode) heartbeat_round() {
	n.round++
	n.round_sent[n.round] = n.now
	if n.round > 64 {
		n.round_sent.delete(n.round - 64)
	}
	n.hb_at = n.now + n.cfg.heartbeat
	for p in n.conf.replicas() {
		if p != n.id {
			n.send_append(p)
		}
	}
	n.update_lease()
}

// broadcast sends the entries proposed since the last round to every peer
// now, without waiting for the next heartbeat (a batch's one send).
pub fn (mut n GrpNode) broadcast() {
	if n.role != .leader {
		return
	}
	for p in n.conf.replicas() {
		if p != n.id && n.next[p] <= n.last_index() {
			n.send_append(p)
		}
	}
}

fn (mut n GrpNode) send_append(p u32) {
	mut next := n.next[p]
	if next == 0 {
		next = n.last_index() + 1
		n.next[p] = next
	}
	prev := next - 1
	if prev < n.snap_index {
		if n.snap_disk {
			// released, not an image: its entries are read back from the log
			// (one fetch at a time per peer; send_fetched sends them)
			if n.fetching[p] != next {
				n.fetching[p] = next
				lim := next + u64(4 * n.cfg.max_batch) - 1
				n.ready.fetch << GrpFetch{
					to:   p
					from: next
					upto: if lim < n.snap_index { lim } else { n.snap_index }
				}
			}
			return
		}
		// the entries it needs are compacted: a snapshot (the host fills in
		// the image, at least as new as snap_index; snapshot_meta)
		n.send(GrpMsg{
			kind:       .snapshot
			to:         p
			prev_index: n.snap_index
			prev_term:  n.snap_term
			snap_conf:  n.snap_conf
			commit:     n.commit
			round:      n.round
		})
		return
	}
	mut ents := []GrpEntry{}
	mut i := next
	for i <= n.last_index() && ents.len < n.cfg.max_batch {
		ents << n.log[int(i - n.snap_index) - 1]
		i++
	}
	n.send(GrpMsg{
		kind:       .append
		to:         p
		prev_index: prev
		prev_term:  n.term_at(prev)
		entries:    ents
		commit:     n.commit
		round:      n.round
	})
}

// update_lease — the newest round a majority acknowledged sets the lease.
fn (mut n GrpNode) update_lease() {
	if n.role != .leader {
		return
	}
	mut best := u64(0)
	mut r := n.round
	for r > 0 && n.round_sent.len > 0 {
		if r !in n.round_sent {
			break
		}
		mut yes := [n.id]
		for p, a in n.acked_round {
			if a >= r {
				yes << p
			}
		}
		if n.conf.agrees(yes) {
			best = r
			break
		}
		r--
	}
	if best > 0 {
		sent := n.round_sent[best]
		if sent > n.contact {
			n.contact = sent
		}
		until := sent + n.cfg.lease_hold()
		if until > n.lease_until {
			n.lease_until = until
		}
	}
}

// propose appends one entry to the leader's log (persisted through the next
// GrpReady, sent at the next broadcast or heartbeat); its index, or an error
// when this node is not the leaseholder.
pub fn (mut n GrpNode) propose(data []u8) !u64 {
	if !n.holds_lease() {
		return error('not-leaseholder')
	}
	e := n.append_local(.data, data, GrpConf{})
	return e.index
}

// change_voters starts a membership change to `voters`: the joint
// configuration first; the leader appends the new one alone once the joint
// one commits. One change at a time.
pub fn (mut n GrpNode) change_voters(voters []u32) !u64 {
	return n.change_voters_with(voters, []u8{})
}

// change_voters_with is change_voters with `data` on the joint configuration
// entry: what the hosts learn about the voters (their addresses), replicated
// with the change itself.
pub fn (mut n GrpNode) change_voters_with(voters []u32, data []u8) !u64 {
	if voters.len == 0 || voters.any(it == 0) {
		return error('a configuration names at least one voter, and no voter 0')
	}
	if !n.holds_lease() {
		return error('not-leaseholder')
	}
	if n.conf.is_joint() || n.pending_conf() {
		return error('a membership change is in progress')
	}
	for p in voters {
		if p in n.conf.learners && n.matched[p] + u64(n.cfg.max_batch) < n.last_index() {
			return error('not-caught-up: learner ${p} holds ${n.matched[p]} of ${n.last_index()}')
		}
	}
	joint := GrpConf{
		voters:   n.conf.voters.clone()
		incoming: voters.clone()
		learners: n.conf.learners.filter(it !in voters)
	}
	for p in voters {
		if p !in n.next {
			n.next[p] = n.last_index() + 1
			n.matched[p] = 0
		}
	}
	e := n.append_local(.config, data, joint)
	return e.index
}

// add_learner adds `id` as a learner of the group: one configuration entry
// (a learner changes no quorum, so no joint step). It is replicated to at
// once, by appends or a snapshot; change_voters promotes it once caught up.
pub fn (mut n GrpNode) add_learner(id u32, data []u8) !u64 {
	if id == 0 {
		return error('no learner 0')
	}
	if !n.holds_lease() {
		return error('not-leaseholder')
	}
	if n.conf.is_joint() || n.pending_conf() {
		return error('a membership change is in progress')
	}
	if n.conf.has(id) || id in n.conf.learners {
		return error('${id} is already in the group')
	}
	mut c := GrpConf{
		voters:   n.conf.voters.clone()
		learners: n.conf.learners.clone()
	}
	c.learners << id
	n.next[id] = n.last_index() + 1
	n.matched[id] = 0
	e := n.append_local(.config, data, c)
	return e.index
}

// conf_settled — no configuration entry is uncommitted and the configuration
// is not joint: a membership change has finished.
pub fn (n &GrpNode) conf_settled() bool {
	return !n.conf.is_joint() && !n.pending_conf()
}

fn (n &GrpNode) pending_conf() bool {
	for i := n.log.len - 1; i >= 0 && n.snap_index + u64(i) + 1 > n.commit; i-- {
		if n.log[i].kind == .config {
			return true
		}
	}
	return false
}

// persisted — the host made the log durable through `index`: a leader's own
// copy counts towards the quorum from now on.
pub fn (mut n GrpNode) persisted(index u64) {
	if n.role != .leader {
		return
	}
	if index > n.matched[n.id] {
		n.matched[n.id] = index
	}
	n.maybe_commit()
}

fn (mut n GrpNode) maybe_commit() {
	if n.role != .leader {
		return
	}
	mut q := grp_quorum_index(n.conf.voters, n.matched)
	if n.conf.is_joint() {
		qi := grp_quorum_index(n.conf.incoming, n.matched)
		if qi < q {
			q = qi
		}
	}
	// only an entry of the leader's own term commits by counting
	if q > n.commit && q <= n.last_index() && n.term_at(q) == n.term {
		n.set_commit(q)
	}
}

fn (mut n GrpNode) set_commit(c u64) {
	if c <= n.commit {
		return
	}
	n.commit = c
	for n.applied < n.commit {
		n.applied++
		n.ready.committed << n.log[int(n.applied - n.snap_index) - 1]
	}
	if n.role == .leader {
		// a committed joint configuration moves on to the new one alone; a
		// committed new one without this leader ends its term here
		if n.conf.is_joint() && !n.pending_conf() {
			n.append_local(.config, []u8{}, GrpConf{
				voters:   n.conf.incoming.clone()
				learners: n.conf.learners.clone()
			})
			n.broadcast()
		} else if !n.conf.has(n.id) && !n.pending_conf() {
			n.become_follower(n.term, 0)
		}
	}
}

// step takes one message at local time `now`.
pub fn (mut n GrpNode) step(now i64, m GrpMsg) {
	n.now = now
	// a pre-vote and its answer carry the proposed term and change no one's
	if m.kind == .prevote {
		n.on_prevote(m)
		return
	}
	if m.kind == .prevote_resp {
		n.on_prevote_resp(m)
		return
	}
	if m.term > n.term {
		if m.kind == .vote && !m.transfer && now - n.heard_at < n.cfg.lease {
			// a leader was heard within a lease: its lease may still hold
			return
		}
		lead := if m.kind in [.append, .snapshot] { m.from } else { u32(0) }
		n.become_follower(m.term, lead)
	} else if m.term < n.term {
		if m.kind in [.vote, .append, .snapshot] {
			// tell a stale sender the newer term
			n.send(GrpMsg{
				kind: if m.kind == .vote { GrpMsgKind.vote_resp } else { GrpMsgKind.append_resp }
				to:   m.from
			})
		}
		return
	}
	match m.kind {
		.vote { n.on_vote(m) }
		.vote_resp { n.on_vote_resp(m) }
		.append { n.on_append(m) }
		.append_resp { n.on_append_resp(m) }
		.snapshot {
			if n.taking {
				n.on_snapshot_held(m)
			} else {
				n.on_snapshot(m)
			}
		}
		.timeout_now {
			// the leaseholder hands over its lease: campaign at once
			if m.from == n.leader && n.role == .follower {
				n.campaign_opt(true)
			}
		}
		else {}
	}
}

fn (mut n GrpNode) on_vote(m GrpMsg) {
	if !m.transfer && n.now - n.heard_at < n.cfg.lease {
		// a lease this node acknowledged may still hold
		return
	}
	granted := (n.vote == 0 || n.vote == m.from) && n.up_to_date(m) && n.role == .follower
	if granted {
		n.set_hard(n.term, m.from)
		n.reset_election()
		if m.transfer {
			// a transfer vote acknowledges the target's lease (§5.2
			// Leaseholder transfer): this voter's lease wait starts over
			n.heard_at = n.now
		}
	}
	n.send(GrpMsg{
		kind:    .vote_resp
		to:      m.from
		granted: granted
	})
}

fn (mut n GrpNode) on_vote_resp(m GrpMsg) {
	if n.role != .candidate || !m.granted {
		return
	}
	n.votes[m.from] = true
	if n.conf.agrees(n.voted()) {
		n.become_leader()
	}
}

fn (mut n GrpNode) on_append(m GrpMsg) {
	if n.role != .follower || n.leader != m.from {
		n.become_follower(n.term, m.from)
	}
	n.heard_at = n.now
	n.reset_election()
	last := n.last_index()
	// below the snapshot the prefix is committed, so it matches the leader's
	if m.prev_index > last || (m.prev_index >= n.snap_index && n.term_at(m.prev_index) != m.prev_term) {
		hint := if m.prev_index > last { last } else { m.prev_index - 1 }
		n.send(GrpMsg{
			kind:  .append_resp
			to:    m.from
			ok:    false
			index: hint
			round: m.round
		})
		return
	}
	mut idx := m.prev_index
	for e in m.entries {
		idx++
		if idx <= n.snap_index {
			continue
		}
		if idx <= n.last_index() {
			if n.log[int(idx - n.snap_index) - 1].term == e.term {
				continue
			}
			// the log-matching rule: cut the conflicting entry and every
			// entry after it (never a committed one: the leader holds those)
			if idx <= n.commit {
				panic('group ${n.id}: a leader asked to cut committed entry ${idx}')
			}
			n.log = n.log[..int(idx - n.snap_index) - 1].clone()
			n.count_bytes()
			if n.ready.truncate_from == 0 || idx < n.ready.truncate_from {
				n.ready.truncate_from = idx
			}
			// entries queued for persistence past the cut are void
			mut keep := []GrpEntry{}
			for q in n.ready.entries {
				if q.index < idx {
					keep << q
				}
			}
			n.ready.entries = keep
		}
		n.log << e
		n.res_bytes += e.data.len
		n.ready.entries << e
	}
	n.conf = n.conf_of_log(n.boot)
	last_new := m.prev_index + u64(m.entries.len)
	if m.commit > n.commit {
		n.set_commit(if m.commit < last_new { m.commit } else { last_new })
	}
	n.send(GrpMsg{
		kind:  .append_resp
		to:    m.from
		ok:    true
		index: last_new
		round: m.round
	})
}

// on_snapshot installs a leader's snapshot newer than this node's commit
// index: the log keeps the entries after its index when it holds that entry
// with its term, else it is dropped whole. The host persists and installs the
// image (GrpReady.snapshot) before it sends the answer.
// on_snapshot_held answers an image while one is being taken off the
// host's drainer (cx-private#2073): the leader is heard (no election, no
// vote for another while its lease may hold) and its round is acknowledged,
// refusing the image for now (its last index), so the leader keeps its lease
// with this voter and sends the image again; the image taken is stepped when
// its entries have landed.
fn (mut n GrpNode) on_snapshot_held(m GrpMsg) {
	if n.role != .follower || n.leader != m.from {
		n.become_follower(n.term, m.from)
	}
	n.heard_at = n.now
	n.reset_election()
	n.send(GrpMsg{
		kind:  .append_resp
		to:    m.from
		ok:    false
		index: n.last_index()
		round: m.round
	})
}

fn (mut n GrpNode) on_snapshot(m GrpMsg) {
	if n.role != .follower || n.leader != m.from {
		n.become_follower(n.term, m.from)
	}
	n.heard_at = n.now
	n.reset_election()
	n.adopt_snapshot(m, m.from, m.round)
}

// install_taken installs an image this node took off the drainer
// (GroupHost.take_first, cx-private#2073) in whatever term it has heard
// since. The image is of committed entries, which no later term undoes; a
// take that outlived its leaseholder's term (cx-private#2036 kind5i: g
// elected every 2-4 s, a take ran 1-3 s) was dropped by step as a stale
// message, the node never held the image its state machine took, and every
// new leaseholder sent it again (a learner 'holds 0' for good). The answer
// goes to the leader this node knows now, with no round: a round is the
// sender's, and the old leader's would acknowledge another's lease.
pub fn (mut n GrpNode) install_taken(now i64, m GrpMsg) {
	if m.term >= n.term {
		n.step(now, m)
		return
	}
	n.now = now
	if n.role != .follower {
		// a candidate or leader of the newer term: it holds what is committed
		return
	}
	n.adopt_snapshot(m, n.leader, 0)
}

// adopt_snapshot makes image `m` the node's own and answers `to` (none for 0)
fn (mut n GrpNode) adopt_snapshot(m GrpMsg, to u32, round u64) {
	idx := m.prev_index
	if idx <= n.commit {
		// it holds every entry through the image already
		if to != 0 {
			n.send(GrpMsg{
				kind:  .append_resp
				to:    to
				ok:    true
				index: n.commit
				round: round
			})
		}
		return
	}
	if idx <= n.last_index() && idx > n.snap_index && n.term_at(idx) == m.prev_term {
		n.log = n.log[int(idx - n.snap_index)..].clone()
	} else {
		// every persisted entry goes: a conflicting suffix must not survive
		if n.ready.truncate_from == 0 || n.snap_index + 1 < n.ready.truncate_from {
			n.ready.truncate_from = n.snap_index + 1
		}
		n.log = []GrpEntry{}
		n.ready.entries = []GrpEntry{}
	}
	n.ready.entries = n.ready.entries.filter(it.index > idx)
	n.snap_index = idx
	n.snap_term = m.prev_term
	n.snap_conf = m.snap_conf
	n.snap_disk = false
	n.runs = []GrpTermRun{}
	n.count_bytes()
	n.commit = idx
	n.applied = idx
	// committed entries queued for the state machine below the image are void
	n.ready.committed = []GrpEntry{}
	n.ready.snapshot = GrpSnapshot{
		index: idx
		term:  m.prev_term
		conf:  m.snap_conf
		data:  m.snap_data
		// the image names no version: the recorded one never goes down (§5.2)
		version: n.snap_version
	}
	n.conf = n.conf_of_log(n.boot)
	if to != 0 {
		n.send(GrpMsg{
			kind:  .append_resp
			to:    to
			ok:    true
			index: idx
			round: round
		})
	}
}

fn (mut n GrpNode) on_append_resp(m GrpMsg) {
	if n.role != .leader {
		return
	}
	if m.round > n.acked_round[m.from] {
		n.acked_round[m.from] = m.round
	}
	if m.ok {
		if m.index > n.matched[m.from] {
			n.matched[m.from] = m.index
		}
		if m.index + 1 > n.next[m.from] {
			n.next[m.from] = m.index + 1
		}
		n.maybe_commit()
		if m.from == n.transfer_to {
			n.transfer_step()
		}
	} else {
		mut nx := n.next[m.from]
		if nx > 1 {
			nx--
		}
		if m.index + 1 < nx {
			nx = m.index + 1
		}
		if nx < 1 {
			nx = 1
		}
		n.next[m.from] = nx
		n.send_append(m.from)
	}
	n.update_lease()
}

// take_ready drains what the node needs done (the order is GrpReady's).
pub fn (mut n GrpNode) take_ready() GrpReady {
	r := n.ready
	n.ready = GrpReady{}
	return r
}

// take_leader_appends takes the appends (heartbeats included) a leader queued
// since its host's last take_ready, leaving everything else in its ready, so
// they leave while the host's drainer is in a flush of the log
// (cx-private#2060 at 10 M). Only a leader's whose ready changes no hard
// state, cuts nothing and installs or compacts no image: the early messages
// of drain() (Raft's parallel leader write), which never depend on the
// leader's own copy being on media.
pub fn (mut n GrpNode) take_leader_appends() []GrpMsg {
	if n.role != .leader || n.ready.msgs.len == 0 || n.ready.hard_changed
		|| n.ready.truncate_from != 0 || n.ready.snapshot != none || n.ready.compacted != none {
		return []GrpMsg{}
	}
	mut out := []GrpMsg{}
	mut keep := []GrpMsg{}
	for m in n.ready.msgs {
		if m.kind == .append {
			out << m
		} else {
			keep << m
		}
	}
	n.ready.msgs = keep
	return out
}
