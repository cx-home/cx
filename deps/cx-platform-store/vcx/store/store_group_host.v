module store

import os
import sync
import time
import cxstore

// store_group_host.v — a node's replication groups (cx-private#784 S2;
// distributed_store.md §5.2): the consensus cores (store_group_core.v) of
// every group this node is a voter of, their ONE shared log file, the
// messages between nodes and the application of committed entries.
//
// - The group log (`<dir>/group.log`) is shared by every group of the node.
//   Each drain writes the hard states, cuts and new entries of every group
//   in one append and flushes it `full` once: one device flush covers every
//   group's entries in a batch. Records are length- and CRC-framed; a torn
//   tail is dropped at open, as the store's own logs are.
// - Messages leave through a GroupTransport (the store's XSP connection
//   between daemons, or a test's in-process network). A node never sends a
//   vote or an append answer before what it promises is on media.
// - Committed entries are applied in index order through the host's apply
//   function, which answers the entry's result. A proposal's waiter gets the
//   result its own entry produced, or `not-leaseholder` when the entry at
//   its index turns out to be another term's.
// - One drainer thread does the I/O; a ticker drives the cores' clocks.
// - The node's clock for transactions (cx-platform-store#18 window 9;
//   distributed_store.md §5.3, store_group_clock.v): every batch it sends
//   carries its hybrid logical clock, its declared max-offset and NTP's
//   timestamps; every batch it takes moves its clock forward and gives its
//   offset monitor a sample. At every tick the monitor decides the fence, and
//   a fenced node's groups step down and do not campaign.

pub interface GroupTransport {
mut:
	send(to u32, payload []u8)
}

pub type GroupApplyFn = fn (group string, e GrpEntry) string

// GroupSnapFn — the state machine's image of `group` for a peer whose next
// entry the log no longer holds: its index (applied, at most the commit
// index) and data. The host fills in the term and the configuration there.
pub type GroupSnapFn = fn (group string) GrpSnapshot

// GroupInstallFn — install a leader's image: the state machine of `group` is
// replaced by it and holds it durably before the call returns (the node then
// promises it holds every entry through its index). It answers whether the
// state machine holds the image: false when its entries could not be taken
// (the leaseholder unreachable or unknown, a stream past the image's head),
// and the state machine is where it was (cx-platform-store#86). A prefetch
// (set_prefetch) answers the same of the entries it takes: an image whose
// prefetch answers false is not stepped, and the leaseholder sends it again.
pub type GroupInstallFn = fn (group string, s GrpSnapshot) bool

// GroupPrefetchFn — the slow half of an install (set_prefetch): takes the
// entries of the image at `s.index` from the leaseholder and answers the
// index through which the state machine now holds every entry (the image's
// index, or past it when the state machine took the leaseholder's state as it
// stood: cx-private#2073), 0 when they could not be taken.
pub type GroupPrefetchFn = fn (group string, s GrpSnapshot) u64

// GroupLogDisk — where a host's group log lives: the node's file (GroupFileDisk),
// or a deterministic simulation's disk (cx-platform-store#18), which can cut
// the power in the middle of an append.
pub interface GroupLogDisk {
mut:
	// the whole log as it is on media, the magic first ('' for a new log)
	read_all() ![]u8
	// append `rec` and flush it `full`; an error means the append may be torn
	append_flush(rec []u8) !
	// cut the log to its first `n` bytes (a torn tail, at open)
	truncate(n int) !
	// replace the whole log by `data` atomically and durably (a compaction's
	// rewrite): after a crash either the old log or the new one is there
	replace(data []u8) !
	close()
}

// GroupFileDisk — the group log as a file (`<dir>/group.log`).
pub struct GroupFileDisk {
	path string
mut:
	log cxstore.HeldAppend
}

fn (mut d GroupFileDisk) read_all() ![]u8 {
	if !os.exists(d.path) {
		os.write_file(d.path, grp_log_magic)!
	}
	return os.read_bytes(d.path)!
}

fn (mut d GroupFileDisk) append_flush(rec []u8) ! {
	if !d.log.append(d.path, rec, true)! {
		return error('group log ${d.path} is missing')
	}
}

fn (mut d GroupFileDisk) truncate(n int) ! {
	os.truncate(d.path, u64(n))!
}

fn (mut d GroupFileDisk) replace(data []u8) ! {
	tmp := d.path + '.tmp'
	mut f := os.create(tmp)!
	f.write(data) or {
		f.close()
		return err
	}
	f.flush()
	if !cxstore.durable_sync(f.fd, .full) {
		f.close()
		return error('group log ${tmp}: fsync failed')
	}
	f.close()
	d.log.close()
	os.mv(tmp, d.path)!
}

fn (mut d GroupFileDisk) close() {
	d.log.close()
}

// GroupConfFn — a configuration entry carrying what the hosts learn about the
// voters (the data of a voter change), as this node persists it or reads it
// back at open; called on the drainer thread, or before start().
pub type GroupConfFn = fn (group string, data []u8)

const grp_log_magic = 'CXGRPLG1\n'
const grp_tick = 10 * time.millisecond

@[heap]
pub struct GroupWaiter {
pub:
	index u64
	term  u64
mut:
	mu     &sync.Mutex = sync.new_mutex()
	done   bool
	result string
	err    string
	// wake — posted once the waiter is answered (settle, void_waiters), so
	// its append returns when its entry applies, not when its own timer next
	// fires (cx-private#2078). Never destroyed: a post may still be running
	// when the append has read its answer; idle, it holds no kernel resource.
	wake &sync.Semaphore = sync.new_semaphore()
}

// wake_up wakes the waiter's append once its answer is set (called after
// w.mu is released)
fn (mut w GroupWaiter) wake_up() {
	w.wake.post()
}

// grp_proto_version — this build's group protocol version
// (distributed_store.md §5.2 Mixed versions): 5 since window 7, 6 since a
// voter catching up from an image takes the request-id window
// (cx-private#2073). A peer whose
// group-step answer names none is a build of window 6 (version 4).
@[heap]
pub const grp_proto_version = u32(6)

// grp_image_rids_version — the group version from which a voter catching up
// from an image takes the leaseholder's state as it stands with its
// request-id window (`group-image-now`, cx-private#2073); below it, the
// image's heads alone, as before (§5.2 Mixed versions: a wire format turns
// on once the group records the version that brought it)
pub const grp_image_rids_version = u32(6)

// grp_transfer_version — the version a voter must have answered to be sent a
// leaseholder transfer (it reads a v4 batch: timeout-now, transfer votes)
pub const grp_transfer_version = u32(4)

// GrpPeerVersions — the newest group protocol version each peer answered,
// written by the links' pumps (or a simulation) and read by the host
@[heap]
pub struct GrpPeerVersions {
mut:
	mu &sync.Mutex = sync.new_mutex()
	v  map[u32]u32
}

pub fn (mut p GrpPeerVersions) answered(id u32, v u32) {
	p.mu.@lock()
	p.v[id] = v
	p.mu.unlock()
}

// version answers what peer `id` last answered, 0 for nothing yet
pub fn (mut p GrpPeerVersions) version(id u32) u32 {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	return p.v[id] or { 0 }
}

// grp_version_of reads a `[group-version v=]` configuration entry's version
pub fn grp_version_of(data []u8) ?u32 {
	t := data.bytestr()
	if !t.starts_with('[group-version ') {
		return none
	}
	v :=
		t.all_after('v=').trim_left('"\'').all_before('"').all_before("'").all_before(']').all_before(' ').u32()
	return if v > 0 { v } else { none }
}

pub struct GroupHost {
pub:
	id  u32
	dir string
mut:
	// a group log write that failed while a group was added (the host must
	// not start on it)
	open_err string
	// window 7: what each peer answered, and each group's recorded version
	// (the newest `[group-version]` entry committed) and the newest any
	// entry in its log names (the fence at start)
	pver        &GrpPeerVersions = unsafe { nil }
	version     map[string]u32
	log_version map[string]u32
	mu          &sync.Mutex = sync.new_mutex()
	io          &sync.Mutex = sync.new_mutex()
	groups      map[string]&GrpNode
	waiters     map[string]&GroupWaiter // keyed grp_wkey(group, index)
	wterms      map[string]u64
	// kept — the waiters in flight at a leaseholder transfer's start (§5.2):
	// the node's clock then; each is answered by its entry's apply, or
	// refused once an election timeout has passed
	kept map[string]i64
	// held — per group, the appends held at a transfer's target while it
	// campaigns (§5.2), proposed in the step it wins
	held      map[string][]&GrpHeld
	// wait_lost_timer — a test seam (cx-private#2078): an append's park is a
	// timed wait whose timer never fires, as box-p read it live (a 200 us
	// nanosleep parked for minutes, run=3, no suspend); only a wake ends it
	wait_lost_timer bool
	// how many images are being taken off the drainer (grp_take_image; stop
	// waits for them; cx-private#2073)
	takers int
	transport GroupTransport
	apply     GroupApplyFn   = unsafe { nil }
	on_conf   GroupConfFn    = unsafe { nil }
	snap_fn   GroupSnapFn    = unsafe { nil }
	install   GroupInstallFn = unsafe { nil }
	// takes an image's entries before the node steps it (set_prefetch)
	prefetch GroupPrefetchFn = unsafe { nil }
	disk      GroupLogDisk
	// the log's size now and right after its last rewrite: a drain rewrites it
	// (every group's hard state, snapshot point and live entries) once it has
	// grown past rewrite_at and twice its size after the last one
	log_bytes  i64
	live_bytes i64
	compacted  bool // a cut or an image since the last rewrite
	// cx-platform-store#179: a delete's cut asks the next drain to rewrite the log at once,
	// whatever its size (erase_want), and the rewrite records what it covered (erase_done);
	// both under mu
	erase_want u64
	erase_done u64
	log_path   string
	cfg        GrpCfg
	seed       u64
	kick       chan bool
	stopping   bool
	threads    []thread
	// what open() read back, per group, until the group is added
	restored map[string]GrpRestored
	applied  map[string]u64
	leading  map[string]bool
	// durable — per group, the last log index this host's own flushes put on
	// media in this process (cx-platform-store#18): a committed entry at or
	// below it applies before the next batch's flush
	durable map[string]u64
	// pending — per group, the committed entries handed over by the node and
	// not yet applied, in index order (cx-private#2029): a drain applies them
	// a slice at a time (grp_apply_slice) between its rounds of messages
	pending map[string][]GrpEntry
	// taken — per group (under pmu), the index through which an image's take
	// wrote the group's entries into the state machine (grp_take_image): a
	// committed entry at or below it never joins `pending`, wherever the node
	// handed it over from (cx-private#2073: applied again, it forked the
	// voter's journal at the image's head)
	taken map[string]u64
	// cx-private#2060: with the threads started, committed entries apply on
	// their own thread (grp_applier), never on the drainer: one apply longer
	// than an election timeout (a store flush stalled in write(2)) silenced the
	// drainer's heartbeats, answers and votes, and the voters elected again
	// under a live leaseholder. pmu guards pending and durable between the two
	// threads; amu is held across each apply (an image install waits it out);
	// akick wakes the applier. A deterministic simulation never starts the
	// threads, and its drain applies as before.
	applier bool
	// cx-private#2060 at 10 M: the drainer is in a flush of the group log (an
	// F_FULLFSYNC under disk load ran 3 s at every election box-p sampled);
	// meanwhile the ticker sends what a leader queues (send_while_flushing)
	flushing bool
	pmu     &sync.Mutex = sync.new_mutex()
	amu     &sync.Mutex = sync.new_mutex()
	akick   chan bool
	// the clock (distributed_store.md §5.3): the wall clock, the HLC, the
	// offset monitor, and per peer the send time (its wall) and receive time
	// (ours) of the newest batch it sent, which the next batch to it echoes
	clock GroupClock = GroupSysClock{}
	hlc   GrpHlc
	mon   GrpClockMon
	echo  map[u32]GrpEcho
	mono  i64 // the node's monotonic clock at its latest tick or receipt
	// per peer, when this node last sent it a batch (its monotonic clock)
	sent_at map[u32]i64
	// per group, where its log holds every grp_ckpt_every-th entry: the start
	// of a read back of its released prefix (store_group_resident.v)
	ckpts map[string][]GrpCkpt
pub mut:
	// quiet: no line on the error stream when this node starts leading a group
	// (a simulation runs thousands of hosts)
	quiet bool
	// rewrite_at: the log size a compaction's rewrite waits for (4 MiB)
	rewrite_at i64 = 4 << 20
	rewrites   int
	// the resident log (distributed_store.md §5.2): a group without an image
	// keeps its newest resident_entries entries, at most resident_bytes of
	// data, in memory; the rest is read back from the group log when needed
	resident_entries int = grp_resident_entries
	resident_bytes   i64 = grp_resident_bytes
	// keep_bytes: how much log data a leader keeps past a voter that is behind
	// rather than compacting it into an image that voter must install
	// (compact_cut, cx-private#2060)
	keep_bytes i64 = grp_keep_bytes
}

// GrpEcho — the newest batch a peer sent: its send time on the peer's wall
// clock, and its receipt on ours.
pub struct GrpEcho {
pub:
	sent     i64
	received i64
}

pub struct GrpRestored {
pub mut:
	hard GrpHard
	snap GrpSnapshot // the log's compacted prefix (index 0: none; no data)
	log  []GrpEntry  // the entries after it
	// where the log holds every grp_ckpt_every-th entry (store_group_resident.v)
	ckpts []GrpCkpt
}

fn grp_now() i64 {
	return i64(time.sys_mono_now())
}

// group_host_open opens (or creates) a node's group log under `dir` and reads
// back every group's hard state and log. Groups are then added with
// add_group, which restores them, and start() runs the threads.
pub fn group_host_open(id u32, dir string, cfg GrpCfg, transport GroupTransport, apply GroupApplyFn) !&GroupHost {
	return group_host_open_flushed(id, dir, cfg, .full, transport, apply)
}

// group_host_open_flushed is group_host_open with the group log flushed at
// `level` (distributed_store.md §5.2: `full` by default; `barrier` a named
// opt-in, `[xsp [group log-durability=barrier]]`, decision 95 (a)).
pub fn group_host_open_flushed(id u32, dir string, cfg GrpCfg, level cxstore.Durability, transport GroupTransport, apply GroupApplyFn) !&GroupHost {
	os.mkdir_all(dir)!
	path := os.join_path(dir, 'group.log')
	return grp_host_open(id, dir, GroupFileDisk{
		path: path
		log:  cxstore.HeldAppend{
			level: level
		}
	}, cfg, transport, apply, u64(grp_now()) ^ (u64(id) << 32))
}

// group_host_open_on opens a host on any GroupLogDisk with a given seed for its
// cores' election timers: what a deterministic simulation drives
// (cx-platform-store#18), with tick_at, receive_at, add_group_at, submit and
// drain in place of the threads and the node's clock.
pub fn group_host_open_on(id u32, disk GroupLogDisk, cfg GrpCfg, transport GroupTransport, apply GroupApplyFn, seed u64) !&GroupHost {
	return grp_host_open(id, '', disk, cfg, transport, apply, seed)
}

fn grp_host_open(id u32, dir string, disk GroupLogDisk, cfg GrpCfg, transport GroupTransport, apply GroupApplyFn, seed u64) !&GroupHost {
	mut h := &GroupHost{
		id:        id
		dir:       dir
		transport: transport
		apply:     apply
		disk:      disk
		cfg:       cfg
		seed:      seed
		kick:      chan bool{cap: 1}
		akick:     chan bool{cap: 1}
		pver:      &GrpPeerVersions{}
	}
	if disk is GroupFileDisk {
		h.log_path = disk.path
	}
	data := h.disk.read_all()!
	restored, valid := grp_log_parse(data, h.log_path)!
	h.restored = restored.clone()
	h.log_bytes = valid
	h.live_bytes = valid
	// cx-platform-store#18: a torn tail (a power cut part way through an
	// append) is cut off here, before anything is appended after it — else
	// every later record sits behind bytes the next replay stops at
	if valid < data.len {
		h.disk.truncate(valid)!
	}
	return h
}

// add_group starts hosting `group` with the voters it was created with
// (`boot`), restored from the log, its state machine at `applied`.
pub fn (mut h GroupHost) add_group(group string, boot []u32, applied u64) {
	h.add_group_at(group, boot, applied, grp_now())
}

// add_group_at is add_group at the node's clock reading `now` (ns).
pub fn (mut h GroupHost) add_group_at(group string, boot []u32, applied u64, now i64) {
	h.add_group_from(group, boot, applied, GrpSnapshot{}, now)
}

// add_group_from is add_group_at for a state machine that installs leaders'
// images: `image` is the newest one it holds durably (index, term and
// configuration; index 0 for none). An image is installed before the log's
// record of it is appended, so a crash between the two leaves a log that does
// not reach the image, or holds another term at its index: that log goes, and
// the group starts from the image.
pub fn (mut h GroupHost) add_group_from(group string, boot []u32, applied u64, image GrpSnapshot, now i64) {
	h.add_group_conf_from(group, GrpConf{ voters: boot }, applied, image, now)
}

// add_group_conf is add_group with a first configuration that also names
// learners (distributed_store.md §5.2 Zones and regions).
pub fn (mut h GroupHost) add_group_conf(group string, boot GrpConf, applied u64) {
	h.add_group_conf_from(group, boot, applied, GrpSnapshot{}, grp_now())
}

// add_group_conf_from is add_group_from with a whole first configuration.
pub fn (mut h GroupHost) add_group_conf_from(group string, boot GrpConf, applied u64, image GrpSnapshot, now i64) {
	if image.index > 0 {
		mut r := h.restored[group] or { GrpRestored{} }
		covers := r.snap.index >= image.index || r.log.any(it.index == image.index
			&& it.term == image.term)
		if !covers {
			r.log = []GrpEntry{}
			r.snap = GrpSnapshot{
				index: image.index
				term:  image.term
				conf:  image.conf
			}
			h.restored[group] = r
			// the log records the image it now starts from before any entry
			// after it: without the record, a later replay starts from the
			// log's older snapshot and drops every entry past the image as a
			// gap (a power cut between an image's install and its record,
			// host-chaos seeds 1102, 3739, 6158)
			mut rec := []u8{}
			grp_log_record(mut rec, grp_rec_snap(group, r.snap))
			h.disk.append_flush(rec) or {
				h.open_err = 'group ${group}: cannot record the image at ${image.index}: ${err.msg()}'
			}
			h.log_bytes += rec.len
		}
	}
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	r := h.restored[group] or { GrpRestored{} }
	h.seed = h.seed * 6364136223846793005 + 1442695040888963407
	h.groups[group] = grp_node_open_snap(h.id, boot, h.cfg, h.seed, now, r.hard, r.snap, r.log,
		applied)
	if h.mon.fenced {
		mut n := h.groups[group] or { return }
		n.set_fenced(true)
	}
	h.applied[group] = if applied > r.snap.index { applied } else { r.snap.index }
	// §5.2 Mixed versions: the compacted prefix names the version it recorded
	if r.snap.version > (h.log_version[group] or { 0 }) {
		h.log_version[group] = r.snap.version
	}
	if r.snap.version > (h.version[group] or { 0 }) {
		h.version[group] = r.snap.version
	}
	for e in r.log {
		if e.kind == .config {
			if v := grp_version_of(e.data) {
				if v > (h.log_version[group] or { 0 }) {
					h.log_version[group] = v
				}
				if e.index <= h.applied[group] && v > (h.version[group] or { 0 }) {
					h.version[group] = v
				}
			}
		}
	}
	if h.on_conf != unsafe { nil } {
		for e in r.log {
			if e.kind == .config && e.data.len > 0 {
				h.on_conf(group, e.data)
			}
		}
	}
	// the resident log (§5.2): what the replay read stays on the log, the node
	// keeps its tail
	h.ckpts[group] = r.ckpts
	h.restored.delete(group)
	if h.snap_fn == unsafe { nil } {
		mut n := h.groups[group] or { return }
		n.release_tail(h.applied[group], h.resident_entries, h.resident_bytes)
	}
}

// set_snapshots names the state machine's image and install functions
// (cx-platform-store#18 window 3); without them the log is never compacted
// and a peer behind the log's first entry is not sent a snapshot.
// set_prefetch names the slow half of an install: what takes an image's
// entries from its leaseholder, idempotent (the install that follows finds
// them taken).
pub fn (mut h GroupHost) set_prefetch(f GroupPrefetchFn) {
	h.prefetch = f
}

pub fn (mut h GroupHost) set_snapshots(snap GroupSnapFn, install GroupInstallFn) {
	h.snap_fn = snap
	h.install = install
}

// compact lets the group's log go through `index`: the state machine holds
// every entry through it durably. The cut is recorded at the next drain.
pub fn (mut h GroupHost) compact(group string, index u64) ! {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	mut n := h.groups[group] or { return error('no group ${group} on node ${h.id}') }
	n.compact(index)!
}

// compact_cut answers where `group`'s log may be compacted when the state
// machine would let it go through `index` (GroupServe.maybe_compact): at a
// leader, no further than a peer behind it whose entries the log still holds
// within keep_bytes (GrpNode.compact_keep, cx-private#2060).
pub fn (mut h GroupHost) compact_cut(group string, index u64) u64 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	n := h.groups[group] or { return index }
	return n.compact_keep(index, h.keep_bytes)
}

// set_on_conf names the function that learns voters from configuration
// entries; set it before add_group.
pub fn (mut h GroupHost) set_on_conf(f GroupConfFn) {
	h.on_conf = f
}

// change_voters runs a membership change of `group` at its leaseholder: the
// joint configuration (old and new voters together, `data` on its entry),
// then the new voters alone. It returns once the new configuration has
// committed, or an error: `not-leaseholder <id>`, a change already in
// progress, or a timeout.
pub fn (mut h GroupHost) change_voters(group string, voters []u32, data []u8, timeout time.Duration) ! {
	h.mu.@lock()
	mut n := h.groups[group] or {
		h.mu.unlock()
		return error('no group ${group} on node ${h.id}')
	}
	n.change_voters_with(voters, data) or {
		msg := err.msg()
		lead := n.leader()
		h.mu.unlock()
		if msg == 'not-leaseholder' {
			return error('not-leaseholder ${lead}')
		}
		return error(msg)
	}
	n.broadcast()
	h.mu.unlock()
	h.kick_drain()
	mut want := voters.clone()
	want.sort()
	deadline := time.now().add(timeout)
	for {
		h.mu.@lock()
		n2 := h.groups[group] or {
			h.mu.unlock()
			return error('group ${group} is gone')
		}
		mut got := n2.conf().voters.clone()
		got.sort()
		done := n2.conf_settled() && got == want
		h.mu.unlock()
		if done {
			return
		}
		if time.now() > deadline {
			return error('timeout: the configuration ${want} did not commit within ${timeout}')
		}
		time.sleep(2 * time.millisecond)
	}
}

// add_learner adds `id` as a learner of `group` at its leaseholder (§5.4
// Replica move): one configuration entry carrying `data` (the learner's
// address, learned by every host from its own log), waited for until it has
// committed. A learner already in the group is not added again.
pub fn (mut h GroupHost) add_learner(group string, id u32, data []u8, timeout time.Duration) ! {
	h.mu.@lock()
	mut n := h.groups[group] or {
		h.mu.unlock()
		return error('no group ${group} on node ${h.id}')
	}
	if id in n.conf().learners && n.conf_settled() {
		h.mu.unlock()
		return
	}
	n.add_learner(id, data) or {
		msg := err.msg()
		lead := n.leader()
		h.mu.unlock()
		if msg == 'not-leaseholder' {
			return error('not-leaseholder ${lead}')
		}
		return error(msg)
	}
	n.broadcast()
	h.mu.unlock()
	h.kick_drain()
	deadline := time.now().add(timeout)
	for {
		h.mu.@lock()
		n2 := h.groups[group] or {
			h.mu.unlock()
			return error('group ${group} is gone')
		}
		done := n2.conf_settled() && id in n2.conf().learners
		h.mu.unlock()
		if done {
			return
		}
		if time.now() > deadline {
			return error('timeout: learner ${id} did not commit within ${timeout}')
		}
		time.sleep(2 * time.millisecond)
	}
}

pub fn (mut h GroupHost) start() {
	h.applier = true
	h.threads << spawn grp_ticker(mut h)
	h.threads << spawn grp_drainer(mut h)
	h.threads << spawn grp_applier(mut h)
}

// stop ends the threads (a clean stop; a kill -9 is just the process ending).
pub fn (mut h GroupHost) stop() {
	h.mu.@lock()
	h.stopping = true
	h.mu.unlock()
	// an image being taken off the drainer ends first (it steps nothing now)
	for _ in 0 .. 6000 {
		h.mu.@lock()
		left := h.takers
		h.mu.unlock()
		if left == 0 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	h.kick_drain()
	h.kick_apply()
	h.threads.wait()
	h.disk.close()
}

fn (mut h GroupHost) kick_drain() {
	select {
		h.kick <- true {}
		else {}
	}
}

fn grp_ticker(mut h GroupHost) {
	for {
		time.sleep(grp_tick)
		if !h.tick_at(grp_now()) {
			return
		}
		h.send_while_flushing()
		h.kick_drain()
	}
}

// tick_at advances every group's clock to `now` (the node's monotonic clock,
// ns); false once the host is stopping. The ticker thread calls it every
// grp_tick; a deterministic simulation (cx-platform-store#18) calls it, and
// drain(), itself with its own clock and never starts the threads.
pub fn (mut h GroupHost) tick_at(now i64) bool {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	if h.stopping {
		return false
	}
	h.mono = now
	// the fence first (distributed_store.md §5.3): a node that is past the
	// clock bound steps down before its groups tick
	if h.mon.evaluate(h.peers(), now) {
		for _, mut n in h.groups {
			n.set_fenced(h.mon.fenced)
		}
		if !h.quiet {
			eprintln('cx store-serve[group]: node ${h.id} ${if h.mon.fenced {
				'stops serving: its wall clock is past 80 % of max-offset'
			} else {
				'serves again: its wall clock is back within max-offset'
			}} (${h.mon.max_offset / 1_000_000} ms; offsets ${h.mon.offsets_ms(now)})')
		}
	}
	for _, mut n in h.groups {
		n.tick(now)
	}
	// a campaign that ended on its timeout refuses what it held
	if h.held.len > 0 {
		h.release_held()
	}
	h.record_versions()
	return true
}

// record_versions — at a leaseholder of a settled configuration whose every
// voter and learner has answered a version past the one the group recorded
// (4 when none), record it (§5.2 Mixed versions). Caller holds h.mu.
fn (mut h GroupHost) record_versions() {
	for name, mut n in h.groups {
		if !n.holds_lease() || n.conf().is_joint() || n.has_pending_conf() {
			continue
		}
		mut gv := grp_proto_version
		c := n.conf()
		for id in c.voters {
			if id != h.id {
				v := h.pver.version(id)
				if v < gv {
					gv = v
				}
			}
		}
		for id in c.learners {
			if id != h.id {
				v := h.pver.version(id)
				if v < gv {
					gv = v
				}
			}
		}
		rec := h.version[name] or { 0 }
		if gv > rec && gv > grp_transfer_version {
			n.record_conf('[group-version v=${gv}]'.bytes()) or { continue }
			n.broadcast()
			h.kick_drain()
		}
	}
}

// lease_left answers how long this node's lease of `group` still holds (ns)
pub fn (mut h GroupHost) lease_left(group string) i64 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	n := h.groups[group] or { return 0 }
	return n.lease_left()
}

// is_stopping — the host is stopping (its threads end)
pub fn (mut h GroupHost) is_stopping() bool {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	return h.stopping
}

// group_version answers `group`'s recorded version (4 when none is recorded)
pub fn (mut h GroupHost) group_version(group string) u32 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	v := h.version[group] or { 0 }
	return if v > grp_transfer_version { v } else { grp_transfer_version }
}

// newest_log_version answers the newest version `group`'s log names (0 for none)
pub fn (mut h GroupHost) newest_log_version(group string) u32 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	return h.log_version[group] or { 0 }
}

// peer_versions answers the table the links write what peers answered into
pub fn (h &GroupHost) peer_versions() &GrpPeerVersions {
	return h.pver
}

// peers answers the daemons this node shares a group with: every replica of
// every group's configuration but itself. Caller holds h.mu.
fn (h &GroupHost) peers() []u32 {
	mut seen := map[u32]bool{}
	for _, n in h.groups {
		for id in n.conf().replicas() {
			if id != h.id {
				seen[id] = true
			}
		}
	}
	mut out := seen.keys()
	out.sort()
	return out
}

// set_clock gives the node its wall clock (a simulation's); the system's
// unless stated.
pub fn (mut h GroupHost) set_clock(c GroupClock) {
	h.mu.@lock()
	h.clock = c
	h.mu.unlock()
}

// set_max_offset declares the cluster's maximum clock offset (ns).
pub fn (mut h GroupHost) set_max_offset(ns i64) {
	h.mu.@lock()
	h.mon.max_offset = ns
	h.mu.unlock()
}

// clock_fence answers whether the node is fenced and, for a refusal, its
// offsets to its peers and the bound (distributed_store.md §5.3, CXER5063).
pub fn (mut h GroupHost) clock_fence() (bool, string, i64) {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	return h.mon.fenced, h.mon.offsets_ms(h.mono), h.mon.max_offset
}

// last_index answers the index of the newest entry in `group`'s log here (a
// leaseholder's: the newest it proposed).
pub fn (mut h GroupHost) last_index(group string) u64 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	n := h.groups[group] or { return 0 }
	return n.last_index()
}

// max_offset answers the declared maximum clock offset (ns).
pub fn (mut h GroupHost) max_offset() i64 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	return h.mon.max_offset
}

// hlc_observe moves the node's HLC past a stamp it applied (a voter that
// becomes leaseholder then stamps above every entry it holds).
pub fn (mut h GroupHost) hlc_observe(st GrpHlc) {
	if st.wall == 0 {
		return
	}
	h.mu.@lock()
	h.hlc.update(st, h.clock.wall())
	h.mu.unlock()
}

// wall_now answers the node's wall-clock reading (ns).
pub fn (mut h GroupHost) wall_now() i64 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	return h.clock.wall()
}

// hlc_now answers a fresh HLC timestamp, above every one the node assigned or
// received.
pub fn (mut h GroupHost) hlc_now() GrpHlc {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	return h.hlc.tick(h.clock.wall())
}

// kick_apply wakes the applier (cx-private#2060)
fn (mut h GroupHost) kick_apply() {
	select {
		h.akick <- true {}
		else {}
	}
}

// grp_applier applies the groups' committed entries as they become durable
// on this host, in index order, off the drainer (cx-private#2060)
fn grp_applier(mut h GroupHost) {
	for {
		_ := <-h.akick
		h.mu.@lock()
		stop := h.stopping
		h.mu.unlock()
		if stop {
			return
		}
		for {
			mut applied := []string{}
			mut any := false
			for {
				// amu before pmu, as the image install takes them
				h.amu.@lock()
				h.pmu.@lock()
				mut g := ''
				mut e := GrpEntry{}
				for name in h.pending.keys() {
					q := h.pending[name] or { continue }
					if q.len > 0 && q[0].index <= (h.durable[name] or { 0 }) {
						g = name
						e = q[0]
						h.pending[name] = q[1..].clone()
						break
					}
				}
				h.pmu.unlock()
				if g == '' {
					h.amu.unlock()
					break
				}
				h.apply_entry(g, e)
				h.amu.unlock()
				any = true
				if g !in applied {
					applied << g
				}
				if applied.len > 0 && h.pending_len_locked() == 0 {
					break
				}
			}
			if !any {
				break
			}
			h.release_applied_groups(applied)
			h.kick_drain()
		}
	}
}

fn grp_drainer(mut h GroupHost) {
	for {
		_ := <-h.kick
		h.mu.@lock()
		stop := h.stopping
		h.mu.unlock()
		if stop {
			return
		}
		h.drain() or { eprintln('cx store: group host ${h.id}: ${err.msg()}') }
	}
}

// receive takes an encoded batch of messages from another node; an error
// refuses the batch (malformed, or a sender that declares another max-offset).
pub fn (mut h GroupHost) receive(payload []u8) ! {
	h.receive_at(grp_now(), payload)!
	h.kick_drain()
}

// receive_at steps the batch's messages at the node's clock reading `now`
// (ns); a simulation drains after it, the daemon's receive kicks the drainer.
// The batch's head moves the HLC forward, records the echo the next batch to
// its sender carries, and gives the offset monitor a sample.
pub fn (mut h GroupHost) receive_at(now i64, payload []u8) ! {
	head, msgs := grp_decode_batch_head(payload)!
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	h.mono = now
	if head.max_offset > 0 && head.max_offset != h.mon.max_offset {
		return error('node ${head.from} declares max-offset ${head.max_offset / 1_000_000} ms; this node ${h.mon.max_offset / 1_000_000} ms')
	}
	if head.from != 0 {
		wall := h.clock.wall()
		h.hlc.update(head.hlc, wall)
		h.echo[head.from] = GrpEcho{
			sent:     head.sent
			received: wall
		}
		if smp := grp_clock_sample(head.echo_sent, head.echo_received, head.sent, wall, now) {
			h.mon.sample(head.from, smp)
		}
	}
	for gm in msgs {
		mut n := h.groups[gm.group] or { continue }
		if gm.msg.kind == .snapshot && h.take_first(gm.group, mut n, gm.msg) {
			continue
		}
		n.step(now, gm.msg)
	}
	if h.held.len > 0 {
		h.release_held()
	}
}

// take_first — an image this voter needs is taken before the node steps it,
// off the drainer (cx-private#2073): the install ran on the drainer, the
// only thread that sends the voter's answers, so a voter installing an image
// answered nothing until it ended (at 10 M, n1 for 2.5 h, while g1 ran on
// two voters). The prefetch (the install's slow, idempotent half: the
// image's entries from the leaseholder) runs on a thread of its own;
// meanwhile the node answers each image message without stepping it
// (GrpNode.on_snapshot_held: the leader is heard and its round
// acknowledged); then the image is stepped as it came and the drainer's
// install finds its entries taken. Caller holds mu. A simulation (no
// threads) steps an image as it comes.
// It answers true when the image is not to be stepped at all: a stopping host
// takes no image, and steps none it has not taken (cx-platform-store#86).
fn (mut h GroupHost) take_first(group string, mut n GrpNode, m GrpMsg) bool {
	if !h.applier || h.prefetch == unsafe { nil } || n.taking {
		return false
	}
	if m.term < n.term() || m.prev_index <= n.commit_index() {
		return false
	}
	if h.stopping {
		return true
	}
	n.taking = true
	h.takers++
	spawn grp_take_image(mut h, group, m)
	return false
}

// grp_take_image runs the prefetch of image `m` of `group` with the applier
// held (no entry applies while the image's entries land), then steps the
// image into the node and drops what was waiting to apply below it, before
// the applier runs again. An image whose entries the prefetch could not take
// is not stepped (cx-platform-store#86): stepped, the node promised every
// entry through its index, answered its leaseholder so and applied what came
// after on a store that does not hold them. The node goes on as it was, and
// the leaseholder, never answered the image, sends it again.
//
// Once taken, every entry through the image's index is in the state machine,
// and none of them applies again (cx-private#2073): what waits to apply below
// the index is dropped, and what the node hands over below it later never
// joins the backlog (`taken`). The node may not make the image its own when
// it is stepped: while the entries were being taken its log caught up and its
// commit passed the image's index (or the image's term went stale), and the
// step is then an acknowledgement only (GrpNode.on_snapshot), with the
// committed entries below the index still queued in the node. The install's
// record (the image's index as applied, its waiters answered) is then made
// here, since no drain round installs the image.
fn grp_take_image(mut h GroupHost, group string, m GrpMsg) {
	h.amu.@lock()
	snap := GrpSnapshot{
		index: m.prev_index
		term:  m.prev_term
		conf:  m.snap_conf
		data:  m.snap_data
	}
	// the index through which the state machine holds every entry: the
	// image's, or past it (the leaseholder's state as it stood, with its
	// request-id window: GroupServe.take_image)
	through := h.prefetch(group, snap)
	took := through >= m.prev_index && through > 0
	h.mu.@lock()
	mut stepped := false
	mut ack_only := false
	if mut n := h.groups[group] {
		n.taking = false
		if took && !h.stopping {
			n.install_taken(h.mono, m)
			stepped = true
			// the node made the image its own only when the step left it as
			// the snapshot of its next ready
			ack_only = if sn := n.ready.snapshot { sn.index != m.prev_index } else { true }
		}
	}
	if !took && !h.quiet {
		eprintln('cx store-serve[group]: group ${group} image ${m.prev_index}: its entries were not taken; it is not stepped (the leaseholder sends it again)')
	}
	h.mu.unlock()
	// what waits to apply below the image is in it, once it is stepped; an
	// image not stepped leaves it to apply
	if stepped {
		h.pmu.@lock()
		if through > (h.taken[group] or { 0 }) {
			h.taken[group] = through
		}
		h.drop_pending(group, through)
		h.pmu.unlock()
	}
	if ack_only {
		// the state machine holds every entry through the image: recorded as
		// installed (the install finds the entries taken), as a drain round
		// records an image the node made its own
		if h.install != unsafe { nil } && !h.install(group, snap) {
			panic('group ${group} on node ${h.id}: the state machine did not record the image at ${m.prev_index} whose entries it took')
		}
	}
	if stepped {
		// entries past the image that the take brought apply no more here
		// (`taken`): the state machine is applied through `through`
		h.mu.@lock()
		if through > (h.applied[group] or { 0 }) {
			h.applied[group] = through
		}
		h.void_waiters(group, through)
		h.mu.unlock()
	}
	h.amu.unlock()
	h.mu.@lock()
	h.takers--
	h.mu.unlock()
	h.kick_drain()
}

// GroupStatus — what a client is told about a group on this node.
pub struct GroupStatus {
pub:
	leaseholder bool
	leader      u32
	term        u64
	commit      u64
	applied     u64
	voters      []u32
	learners    []u32
	settled     bool // no membership change in flight
}

pub fn (mut h GroupHost) status(group string) ?GroupStatus {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	n := h.groups[group] or { return none }
	return GroupStatus{
		leaseholder: n.holds_lease()
		leader:      n.leader()
		term:        n.term()
		commit:      n.commit_index()
		applied:     h.applied[group]
		voters:      n.conf().members()
		learners:    n.conf().learners.clone()
		settled:     n.conf_settled()
	}
}

// transfer_start starts moving `group`'s lease to voter `to` (§5.2
// Leaseholder transfer) without waiting: an error at once when this node
// is not the leader (`not-leaseholder <id>`) or `to` is not another voter.
pub fn (mut h GroupHost) transfer_start(group string, to u32) ! {
	h.mu.@lock()
	mut n := h.groups[group] or {
		h.mu.unlock()
		return error('no group ${group} on node ${h.id}')
	}
	// only to a voter whose build reads a transfer (§5.2 Mixed versions)
	if n.role() == .leader {
		v := h.pver.version(to)
		if v < grp_transfer_version {
			h.mu.unlock()
			said := if v == 0 {
				'not answered its group protocol version yet'
			} else {
				'answered version ${v}'
			}
			need := grp_transfer_version
			return error('transfer: voter ${to} has ${said}; a transfer needs ${need} or more')
		}
	}
	n.transfer(to) or {
		h.mu.unlock()
		return err
	}
	h.keep_in_flight(group)
	h.mu.unlock()
	h.kick_drain()
}

// keep_in_flight marks every waiter of `group` as in flight at a transfer's
// start (caller holds mu; §5.2 Leaseholder transfer): the target holds each
// one's entry before timeout-now goes, so it commits under this leader's
// quorum or in the target's first term and its apply answers the waiter —
// the client sends nothing again. lapsed refuses it only once an election
// timeout has passed, or once this log no longer holds its entry in its term.
fn (mut h GroupHost) keep_in_flight(group string) {
	prefix := '${group}\x00'
	at := grp_now()
	for key in h.waiters.keys() {
		if key.starts_with(prefix) {
			h.kept[key] = at
		}
	}
}

// transfer moves `group`'s lease to voter `to` and returns once this node
// knows `to` as its leader; an error when the transfer is refused, or
// `transfer abandoned: …` when it does not complete within `timeout`
// (the old leaseholder steps down after an election timeout).
pub fn (mut h GroupHost) transfer(group string, to u32, timeout time.Duration) ! {
	h.transfer_start(group, to)!
	deadline := time.now().add(timeout)
	for {
		h.mu.@lock()
		n := h.groups[group] or {
			h.mu.unlock()
			return error('group ${group} is gone')
		}
		role := n.role()
		lead := n.leader()
		failed := n.transfer_abandoned()
		h.mu.unlock()
		if role != .leader && lead == to {
			return
		}
		if failed {
			return error('transfer abandoned: ${to} did not take the lease within an election timeout')
		}
		if lead != 0 && lead != to {
			return error('transfer abandoned: ${lead} leads')
		}
		if time.now() > deadline {
			return error('transfer abandoned: ${to} did not take the lease within ${timeout}')
		}
		time.sleep(2 * time.millisecond)
	}
}

// propose hands `data` to the group's leaseholder and waits until the entry
// applies here; its result, or an error: `not-leaseholder <id>` (the leader
// this node knows of, 0 for none) or a timeout.
pub fn (mut h GroupHost) propose(group string, data []u8, timeout time.Duration) !string {
	return h.propose_opt(group, data, timeout, false, GrpHlc{})
}

// propose_stamped is propose for an append the leaseholder stamps with its
// HLC (distributed_store.md §5.3): the stamp is taken under the host's lock
// with the proposal, above `floor` (the stream's timestamp cache), and the
// HLC moves with it.
pub fn (mut h GroupHost) propose_stamped(group string, data []u8, timeout time.Duration, floor GrpHlc) !string {
	return h.propose_opt(group, data, timeout, true, floor)
}

fn (mut h GroupHost) propose_opt(group string, data []u8, timeout time.Duration, stamp bool, floor GrpHlc) !string {
	mut w := h.submit_held(group, data, stamp, floor, time.now().add(timeout))!
	h.kick_drain()
	deadline := time.now().add(timeout)
	for {
		done, res, e := w.answer()
		if done {
			if e != '' {
				return error(e)
			}
			return res
		}
		if time.now() > deadline {
			return error('timeout: the entry at ${w.index} did not apply within ${timeout}')
		}
		// at every look (a park is at most 5 ms): a node that lost its lease
		// or its term answers at once (#784 M3), so the client finds the new
		// leaseholder instead of waiting out a partition — except an append
		// in flight at a transfer's start, which its entry's apply answers
		// (§5.2). The entry may still commit under the next leader; the
		// client's retry carries the same request id and the group applies it
		// once (store_group_serve.v).
		if lead := h.lapsed(group, w) {
			return error('not-leaseholder ${lead}')
		}
		h.park(mut w, grp_park_max)
	}
	return error('unreachable')
}

// grp_park_max — the longest an append parks between two looks at its lease
const grp_park_max = 5 * time.millisecond

// park — an append's wait for its entry between two looks at its answer: on
// its waiter's wake, which settle and void_waiters post, bounded by `d` for
// the lease and deadline checks. Before cx-private#2078 it was a 200 us
// nanosleep poll, and box-p read such sleeps parked for minutes (run=3, no
// suspend) with the entry long applied: the answer waited on a timer. A wake
// needs no timer to end the wait.
fn (mut h GroupHost) park(mut w GroupWaiter, d time.Duration) {
	if h.wait_lost_timer {
		w.wake.wait()
		w.wake.post()
		return
	}
	w.wake.timed_wait(d)
}

// transfer_campaigning — this node campaigns on a leaseholder transfer of
// `group` (§5.2): an append sent here is held, not refused
pub fn (mut h GroupHost) transfer_campaigning(group string) bool {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	n := h.groups[group] or { return false }
	return n.transfer_campaigning()
}

// GrpHeld — an append that reached a leaseholder transfer's target while it
// campaigns (§5.2): proposed in the step the target wins, or refused when the
// campaign is lost
@[heap]
struct GrpHeld {
	data  []u8
	stamp bool
	floor GrpHlc
mut:
	mu   &sync.Mutex = sync.new_mutex()
	done bool
	w    &GroupWaiter = unsafe { nil }
	err  string
}

// submit_held proposes `data`, or holds it at a transfer's target while it
// campaigns (distributed_store.md §5.2 Leaseholder transfer), for at most an
// election timeout and never past `deadline`: the step that wins proposes it
// right after its term's no-op, so both reach media in one flush, instead of
// a refusal the client retries after a sleep. A lost campaign refuses it,
// naming the leader the node knows.
fn (mut h GroupHost) submit_held(group string, data []u8, stamp bool, floor GrpHlc, deadline time.Time) !&GroupWaiter {
	h.mu.@lock()
	n := h.groups[group] or {
		h.mu.unlock()
		return error('no group ${group} on node ${h.id}')
	}
	if !n.transfer_campaigning() {
		h.mu.unlock()
		return h.submit_opt(group, data, stamp, floor)
	}
	mut p := &GrpHeld{
		data:  data
		stamp: stamp
		floor: floor
	}
	mut q := h.held[group] or { []&GrpHeld{} }
	q << p
	h.held[group] = q
	h.mu.unlock()
	limit := time.now().add(time.Duration(h.cfg.election_hi))
	for {
		p.mu.@lock()
		done, w, e := p.done, p.w, p.err
		p.mu.unlock()
		if done {
			if e != '' {
				return error(e)
			}
			return w
		}
		now := time.now()
		if now > deadline || now > limit {
			h.mu.@lock()
			hq := h.held[group] or { []&GrpHeld{} }
			left := hq.filter(voidptr(it) != voidptr(p))
			if left.len < hq.len {
				// still held: the campaign has not ended; refuse as before
				h.held[group] = left
				h.mu.unlock()
				return h.submit_opt(group, data, stamp, floor)
			}
			h.mu.unlock()
		}
		time.sleep(200 * time.microsecond)
	}
	return error('unreachable')
}

// release_held answers the appends held at a transfer's target once its
// campaign has ended (caller holds mu): in the step it wins each is proposed
// after the no-op, in arrival order; a lost campaign refuses them, naming
// the leader the node knows.
fn (mut h GroupHost) release_held() {
	for group in h.held.keys() {
		mut n := h.groups[group] or {
			h.held.delete(group)
			continue
		}
		if n.transfer_campaigning() {
			continue
		}
		mut q := h.held[group] or { []&GrpHeld{} }
		h.held.delete(group)
		for mut p in q {
			mut w := &GroupWaiter(unsafe { nil })
			mut e := 'not-leaseholder ${n.leader()}'
			if n.holds_lease() {
				if pw := h.submit_locked(group, mut n, p.data, p.stamp, p.floor) {
					w = pw
					e = ''
				} else {
					e = err.msg()
				}
			}
			p.mu.@lock()
			p.w = w
			p.err = e
			p.done = true
			p.mu.unlock()
		}
	}
}

// lapsed — the leader this node knows of (0 for none) when the waiter `w`'s
// node no longer holds the lease of the term it proposed in; its waiter is
// dropped. none while it may still settle as proposed.
fn (mut h GroupHost) lapsed(group string, w &GroupWaiter) ?u32 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	n := h.groups[group] or { return none }
	if n.holds_lease() && n.term() == w.term {
		return none
	}
	key := grp_wkey(group, w.index)
	cur := h.waiters[key] or { return none }
	if voidptr(cur) != voidptr(w) {
		return none
	}
	// in flight at a transfer's start (§5.2): its entry's apply answers it
	if at := h.kept[key] {
		if grp_now() - at <= h.cfg.election_hi && n.term_at(w.index) == w.term {
			return none
		}
	}
	h.waiters.delete(key)
	h.wterms.delete(key)
	h.kept.delete(key)
	return n.leader()
}

// submit hands `data` to the group's leaseholder and answers the waiter its
// entry settles (answer()) without waiting: propose's first half, and what a
// simulation calls before it drains.
pub fn (mut h GroupHost) submit(group string, data []u8) !&GroupWaiter {
	return h.submit_opt(group, data, false, GrpHlc{})
}

fn (mut h GroupHost) submit_opt(group string, data []u8, stamp bool, floor GrpHlc) !&GroupWaiter {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	mut n := h.groups[group] or { return error('no group ${group} on node ${h.id}') }
	return h.submit_locked(group, mut n, data, stamp, floor)
}

// submit_locked proposes `data` at `n` and registers its waiter (caller holds mu).
fn (mut h GroupHost) submit_locked(group string, mut n GrpNode, data []u8, stamp bool, floor GrpHlc) !&GroupWaiter {
	payload := if stamp && n.holds_lease() {
		mut st := h.hlc.tick(h.clock.wall())
		if !floor.less(st) {
			st = h.hlc.update(floor, h.clock.wall())
		}
		grp_stamp_data(st, data)
	} else {
		data
	}
	idx := n.propose(payload) or { return error('not-leaseholder ${n.leader()}') }
	mut w := &GroupWaiter{
		index: idx
		term:  n.term()
	}
	h.waiters[grp_wkey(group, idx)] = w
	h.wterms[grp_wkey(group, idx)] = n.term()
	n.broadcast()
	return w
}

// answer: whether the waiter's entry has settled, its result, and its error
// ('' when it applied as proposed).
pub fn (mut w GroupWaiter) answer() (bool, string, string) {
	w.mu.@lock()
	defer {
		w.mu.unlock()
	}
	return w.done, w.result, w.err
}

// read_barrier is a linearizable read's barrier at the leaseholder
// (distributed_store §5.2 Reads). It takes the group's read index while this
// node holds the lease and waits until the state machine has applied
// through it. A read served from the store after it returns sees every
// append acknowledged before the barrier began. Elsewhere it refuses with
// `not-leaseholder <id>` (the leader this node knows of, 0 for none). A new
// leaseholder waits here until the no-op of its term commits.
pub fn (mut h GroupHost) read_barrier(group string, timeout time.Duration) !u64 {
	deadline := time.now().add(timeout)
	for {
		h.mu.@lock()
		n := h.groups[group] or {
			h.mu.unlock()
			return error('no group ${group} on node ${h.id}')
		}
		idx := n.read_index() or {
			msg := err.msg()
			lead := n.leader()
			h.mu.unlock()
			if msg.starts_with('not-ready') {
				if time.now() > deadline {
					return error('timeout: ${msg}')
				}
				time.sleep(time.millisecond)
				continue
			}
			return error('not-leaseholder ${lead}')
		}
		h.mu.unlock()
		h.wait_applied(group, idx, deadline)!
		return idx
	}
	return error('unreachable')
}

// read_at is a read at timestamp T's barrier at the leaseholder
// (distributed_store §5.5 The query): under the lease it moves the node's HLC
// past T, so every append stamped after it is stamped above T, and waits
// until the state machine has applied every entry the leaseholder's log
// holds then — committed or not yet — so every append stamped at or below T
// is applied before the read. A second read at T answers the same. Elsewhere
// it refuses as read_barrier does.
pub fn (mut h GroupHost) read_at(group string, t GrpHlc, timeout time.Duration) !u64 {
	deadline := time.now().add(timeout)
	for {
		h.mu.@lock()
		n := h.groups[group] or {
			h.mu.unlock()
			return error('no group ${group} on node ${h.id}')
		}
		ri := n.read_index() or {
			msg := err.msg()
			lead := n.leader()
			h.mu.unlock()
			if msg.starts_with('not-ready') {
				if time.now() > deadline {
					return error('timeout: ${msg}')
				}
				time.sleep(time.millisecond)
				continue
			}
			return error('not-leaseholder ${lead}')
		}
		if t.wall != 0 {
			h.hlc.update(t, h.clock.wall())
		}
		last := n.last_index()
		h.mu.unlock()
		idx := if last > ri { last } else { ri }
		h.wait_applied(group, idx, deadline)!
		return idx
	}
	return error('unreachable')
}

// read_index_now is a linearizable read's barrier index without the wait: the
// group's read index while this node holds the lease, or an error
// (`not-ready …`, `not-leaseholder <id>`). The read is served once
// applied_index reaches it (a simulation's read_barrier).
pub fn (mut h GroupHost) read_index_now(group string) !u64 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	n := h.groups[group] or { return error('no group ${group} on node ${h.id}') }
	return n.read_index() or {
		if err.msg().starts_with('not-ready') {
			return err
		}
		return error('not-leaseholder ${n.leader()}')
	}
}

// applied_index — the index the group's state machine on this node has
// applied through.
pub fn (mut h GroupHost) applied_index(group string) u64 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	return h.applied[group] or { 0 }
}

// wait_applied waits until the group's state machine on this node has
// applied through `index`, or the deadline passes.
pub fn (mut h GroupHost) wait_applied(group string, index u64, deadline time.Time) ! {
	for {
		h.mu.@lock()
		a := h.applied[group] or { 0 }
		h.mu.unlock()
		if a >= index {
			return
		}
		if time.now() > deadline {
			return error('timeout: applied ${a} of ${index}')
		}
		time.sleep(200 * time.microsecond)
	}
}

struct GrpBatch {
	group string
	ready GrpReady
	// a leader's batch with no hard-state change, cut or snapshot: its
	// messages go out while its own copy is written (distributed_store.md §5.2)
	early bool
}

// drain carries out every group's GrpReady: the early messages (a leader's
// appends, Raft's parallel leader write), one log append and one `full` flush
// for all of them, then the other messages, then the applies. A leader's own
// copy counts toward the commit only once it is on media (persisted), so an
// early send never lets an entry commit on fewer durable copies than a quorum.
fn (mut h GroupHost) drain() ! {
	h.io.@lock()
	defer {
		h.io.unlock()
	}
	for {
		mut batch := []GrpBatch{}
		h.mu.@lock()
		for name, mut n in h.groups {
			lead := n.role() == .leader
			if lead != (h.leading[name] or { false }) {
				h.leading[name] = lead
				if lead && !h.quiet {
					eprintln('cx store-serve[group]: node ${h.id} leads group ${name} in term ${n.term()}')
				}
			}
			r := n.take_ready()
			if !r.empty() {
				batch << GrpBatch{
					group: name
					ready: r
					early: lead && !r.hard_changed && r.truncate_from == 0 && r.snapshot == none
						&& r.compacted == none
				}
			}
		}
		h.mu.unlock()
		if batch.len == 0 {
			if !h.applier && h.pending_len() > 0 {
				// a backlog of committed entries: one slice, then the node's
				// messages again (its heartbeats and answers)
				applied := h.apply_pending(map[string]u64{}, false)
				h.release_applied_groups(applied)
				continue
			}
			h.probe()
			h.maybe_rewrite()!
			return
		}
		mut rec := []u8{}
		// the checkpoints this batch writes (store_group_resident.v): per batch
		// entry, its cut and its every grp_ckpt_every-th entry's record
		mut ck := []GrpCkpt{}
		mut ckb := []int{}
		base := h.log_bytes
		for bi, b in batch {
			if b.ready.hard_changed {
				grp_log_record(mut rec, grp_rec_hard(b.group, b.ready.hard))
			}
			if b.ready.truncate_from > 0 {
				grp_log_record(mut rec, grp_rec_cut(b.group, b.ready.truncate_from))
				ck << GrpCkpt{
					index: b.ready.truncate_from
					off:   -1
				}
				ckb << bi
			}
			if sn := b.ready.snapshot {
				grp_log_record(mut rec, grp_rec_snap(b.group, sn))
				h.compacted = true
				ck << GrpCkpt{
					index: sn.index
					off:   -2
				}
				ckb << bi
			}
			if c := b.ready.compacted {
				grp_log_record(mut rec, grp_rec_snap(b.group, c))
				h.compacted = true
				ck << GrpCkpt{
					index: c.index
					off:   -2
				}
				ckb << bi
			}
			for e in b.ready.entries {
				if e.index % grp_ckpt_every == 0 {
					ck << GrpCkpt{
						index: e.index
						off:   base + rec.len
					}
					ckb << bi
				}
				grp_log_record(mut rec, grp_rec_entry(b.group, e))
			}
		}
		// an installed image is the state machine's, durably, before the
		// snapshot record that lets the log go below it is on media
		for b in batch {
			if sn := b.ready.snapshot {
				// what was waiting to apply below the image is in the image
				// (an apply in flight on the applier finishes first). An image
				// stepped without its prefetch (a host whose threads are not
				// started) is taken here, with the applier held: the state
				// machine may take it past its index (GroupServe.take_image),
				// and no entry it holds applies again (`taken`, cx-private#2073)
				h.amu.@lock()
				h.pmu.@lock()
				mut floor := h.taken[b.group] or { 0 }
				h.pmu.unlock()
				if floor < sn.index && h.prefetch != unsafe { nil } {
					through := h.prefetch(b.group, sn)
					if through >= sn.index {
						floor = through
					}
				}
				h.pmu.@lock()
				if floor > (h.taken[b.group] or { 0 }) {
					h.taken[b.group] = floor
				}
				h.drop_pending(b.group, if floor > sn.index { floor } else { sn.index })
				h.pmu.unlock()
				h.amu.unlock()
				// a state machine that cannot hold the image the node has
				// stepped stops the node here, before the snapshot record or
				// the node's answer is out: past this point it would promise
				// entries its store does not hold (cx-platform-store#86). A
				// daemon steps an image only once its prefetch took it, so
				// the install finds its entries there.
				if h.install != unsafe { nil } && !h.install(b.group, sn) {
					panic('group ${b.group} on node ${h.id}: the state machine did not install the image at ${sn.index} the node stepped')
				}
				held := if floor > sn.index { floor } else { sn.index }
				h.mu.@lock()
				if held > (h.applied[b.group] or { 0 }) {
					h.applied[b.group] = held
				}
				h.void_waiters(b.group, held)
				h.mu.unlock()
			}
		}
		h.send_batch(batch, true)
		// the batch's committed entries join the group's backlog
		mut limit := map[string]u64{}
		h.pmu.@lock()
		for b in batch {
			if b.ready.committed.len > 0 {
				// none at or below an image the state machine took already
				// (grp_take_image, cx-private#2073)
				floor := h.taken[b.group] or { 0 }
				mut q := h.pending[b.group] or { []GrpEntry{} }
				for e in b.ready.committed {
					if e.index > floor {
						q << e
					}
				}
				h.pending[b.group] = q
			}
			limit[b.group] = grp_apply_limit(b.ready, h.durable[b.group] or { 0 })
		}
		h.pmu.unlock()
		// the committed entries this host already holds on media apply before
		// this batch's flush, not after it: an entry that committed while the
		// last batch was flushing is answered one flush sooner (on the applier,
		// up to what is durable, when the threads run)
		mut applied := if h.applier {
			h.kick_apply()
			[]string{}
		} else {
			h.apply_pending(limit, true)
		}
		if rec.len > 0 {
			h.mu.@lock()
			h.flushing = true
			h.mu.unlock()
			h.disk.append_flush(rec) or {
				h.mu.@lock()
				h.flushing = false
				h.mu.unlock()
				return err
			}
			h.mu.@lock()
			h.flushing = false
			h.mu.unlock()
			h.log_bytes += rec.len
		}
		h.note_ckpts(batch, ck, ckb)
		h.pmu.@lock()
		for b in batch {
			h.durable[b.group] = grp_durable_after(b.ready, h.durable[b.group] or { 0 })
		}
		h.pmu.unlock()
		// what a configuration entry says about the voters, once it is on media
		if h.on_conf != unsafe { nil } {
			for b in batch {
				for e in b.ready.entries {
					if e.kind == .config && e.data.len > 0 {
						h.on_conf(b.group, e.data)
					}
				}
			}
		}
		// a leader's own copy counts once it is on media
		h.mu.@lock()
		for b in batch {
			if b.ready.entries.len > 0 {
				mut n := h.groups[b.group] or { continue }
				n.persisted(b.ready.entries.last().index)
			}
		}
		h.mu.unlock()
		h.send_batch(batch, false)
		if h.applier {
			h.kick_apply()
		} else {
			for g in h.apply_pending(map[string]u64{}, false) {
				if g !in applied {
					applied << g
				}
			}
		}
		// the resident log (§5.2): a peer's released entries read back from the
		// log, then each group lets go of what it applied past its tail
		h.serve_fetches(batch)
		for b in batch {
			if b.group !in applied {
				applied << b.group
			}
		}
		h.release_applied_groups(applied)
	}
}

// grp_apply_slice — how long one drain round applies committed entries
// before it takes the nodes' messages again (cx-private#2029). A host's
// heartbeats, append answers and votes leave only from its drainer; applying
// a whole backlog at once (each apply a store flush) silenced them past an
// election timeout and the voters elected again under a live leaseholder.
// A quarter of the heartbeat interval keeps every heartbeat on time.
fn (h &GroupHost) apply_slice() time.Duration {
	return time.Duration(h.cfg.heartbeat / 4)
}

// pending_len_locked — pending_len under pmu
fn (mut h GroupHost) pending_len_locked() int {
	h.pmu.@lock()
	defer {
		h.pmu.unlock()
	}
	return h.pending_len()
}

fn (h &GroupHost) pending_len() int {
	mut n := 0
	for _, q in h.pending {
		n += q.len
	}
	return n
}

// drop_pending forgets the group's backlog at or below `index` (an image
// installed over it)
fn (mut h GroupHost) drop_pending(group string, index u64) {
	q := h.pending[group] or { return }
	mut keep := []GrpEntry{}
	for e in q {
		if e.index > index {
			keep << e
		}
	}
	h.pending[group] = keep
}

// grp_apply_limit — the highest index of a batch's group that may apply
// before the batch's flush: what is on media (`durable`), never at or past a
// cut the batch makes, nothing when the batch installs an image
fn grp_apply_limit(r GrpReady, durable u64) u64 {
	if r.snapshot != none {
		return 0
	}
	mut limit := durable
	if r.truncate_from > 0 && r.truncate_from - 1 < limit {
		limit = r.truncate_from - 1
	}
	return limit
}

// apply_pending applies the groups' backlogs in index order, one entry of
// each group in turn, for at most one slice (at least one entry when any is
// ready); `before_flush` applies only what is on media (`limit` per group of
// the batch, `durable` otherwise). Answers the groups it applied in.
fn (mut h GroupHost) apply_pending(limit map[string]u64, before_flush bool) []string {
	deadline := time.now().add(h.apply_slice())
	mut groups := []string{}
	mut done := false
	for !done {
		mut progressed := false
		for g in h.pending.keys() {
			q := h.pending[g] or { continue }
			if q.len == 0 {
				continue
			}
			e := q[0]
			if before_flush {
				lim := limit[g] or { h.durable[g] or { 0 } }
				if e.index > lim {
					continue
				}
			}
			h.pending[g] = q[1..].clone()
			h.apply_entry(g, e)
			progressed = true
			if g !in groups {
				groups << g
			}
			if time.now() >= deadline {
				done = true
				break
			}
		}
		if !progressed {
			break
		}
	}
	return groups
}

// grp_apply_early — how many of a batch's committed entries apply before its
// flush (distributed_store.md §5.2, one flush depth): the prefix this host
// already holds on media (at or below `durable`), never past a cut the batch
// makes, and none when the batch installs an image
fn grp_apply_early(r GrpReady, durable u64) int {
	if r.snapshot != none {
		return 0
	}
	mut limit := durable
	if r.truncate_from > 0 && r.truncate_from - 1 < limit {
		limit = r.truncate_from - 1
	}
	mut n := 0
	for e in r.committed {
		if e.index > limit {
			break
		}
		n++
	}
	return n
}

// grp_durable_after — the group's last index on media once a batch's record
// is flushed: an image's index, then a cut, then the entries appended
fn grp_durable_after(r GrpReady, durable u64) u64 {
	mut d := durable
	if sn := r.snapshot {
		d = sn.index
	}
	if r.truncate_from > 0 && r.truncate_from - 1 < d {
		d = r.truncate_from - 1
	}
	if r.entries.len > 0 {
		d = r.entries.last().index
	}
	return d
}

// apply_entry applies one committed entry of `group` and settles its waiter
fn (mut h GroupHost) apply_entry(group string, e GrpEntry) {
	res := if e.kind == .data && h.apply != unsafe { nil } {
		h.apply(group, e)
	} else {
		''
	}
	h.mu.@lock()
	h.applied[group] = e.index
	if e.kind == .config {
		if v := grp_version_of(e.data) {
			if v > (h.version[group] or { 0 }) {
				h.version[group] = v
				if !h.quiet {
					eprintln('cx store-serve[group]: group ${group} records group protocol version ${v}')
				}
			}
			if v > (h.log_version[group] or { 0 }) {
				h.log_version[group] = v
			}
		}
	}
	h.settle(group, e, res)
	h.mu.unlock()
}

// send_batch sends the messages of the batch's early groups (early) or of
// its other groups (!early), one envelope batch per peer.
fn (mut h GroupHost) send_batch(batch []GrpBatch, early bool) {
	mut out := map[u32][]GrpEnvelope{}
	for b in batch {
		if b.early != early {
			continue
		}
		for m0 in b.ready.msgs {
			mut m := m0
			if m.kind == .snapshot {
				// the state machine's image, as new as it has
				m = h.fill_snapshot(b.group, m) or { continue }
			}
			mut q := out[m.to] or { []GrpEnvelope{} }
			q << GrpEnvelope{
				group: b.group
				msg:   m
			}
			out[m.to] = q
		}
	}
	for to, ms in out {
		h.mu.@lock()
		head := h.batch_head(to)
		h.mu.unlock()
		h.transport.send(to, grp_encode_batch_head(head, ms))
	}
}

// batch_head stamps a batch to `to` (distributed_store.md §5.3): this node's
// id, max-offset and HLC, its send time, and the echo of the newest batch it
// took from `to`. Caller holds h.mu.
fn (mut h GroupHost) batch_head(to u32) GrpBatchHead {
	wall := h.clock.wall()
	e := h.echo[to] or { GrpEcho{} }
	h.sent_at[to] = h.mono
	return GrpBatchHead{
		from:          h.id
		max_offset:    h.mon.max_offset
		hlc:           h.hlc.tick(wall)
		sent:          wall
		echo_sent:     e.sent
		echo_received: e.received
	}
}

// send_while_flushing — on the ticker, while the drainer is in a flush of
// the group log: every leader's queued appends and heartbeats leave now, not
// when the flush returns (cx-private#2060 at 10 M: one flush longer than an
// election timeout silenced the leaseholder, and its voters elected again).
// They are drain()'s early messages: a leader's own copy counts toward a
// commit only once its flush is done (persisted), so sending them before it
// never lets an entry commit on fewer durable copies than a quorum.
fn (mut h GroupHost) send_while_flushing() {
	h.mu.@lock()
	if !h.flushing {
		h.mu.unlock()
		return
	}
	mut out := map[u32][]GrpEnvelope{}
	for name, mut n in h.groups {
		for m in n.take_leader_appends() {
			mut q := out[m.to] or { []GrpEnvelope{} }
			q << GrpEnvelope{
				group: name
				msg:   m
			}
			out[m.to] = q
		}
	}
	mut heads := map[u32]GrpBatchHead{}
	for to, _ in out {
		heads[to] = h.batch_head(to)
	}
	h.mu.unlock()
	for to, ms in out {
		h.transport.send(to, grp_encode_batch_head(heads[to] or { continue }, ms))
	}
}

// probe sends every peer this node has sent nothing for a heartbeat interval
// an empty batch — its head alone — so every pair of daemons exchanges clock
// samples: the followers of a group otherwise send each other nothing, and
// the offset monitor needs a fresh sample from a majority of its peers
// (distributed_store.md §5.3).
fn (mut h GroupHost) probe() {
	h.mu.@lock()
	mut to := []u32{}
	mut heads := []GrpBatchHead{}
	for p in h.peers() {
		if p !in h.sent_at || h.mono - (h.sent_at[p] or { 0 }) >= h.cfg.heartbeat {
			to << p
			heads << h.batch_head(p)
		}
	}
	h.mu.unlock()
	for i, p in to {
		h.transport.send(p, grp_encode_batch_head(heads[i], []GrpEnvelope{}))
	}
}

// fill_snapshot puts the state machine's image into a snapshot message: its
// index, the term and configuration there, its data; none without an image
// at least as new as the log's first entry (the next heartbeat retries).
fn (mut h GroupHost) fill_snapshot(group string, m GrpMsg) ?GrpMsg {
	if h.snap_fn == unsafe { nil } {
		return none
	}
	img := h.snap_fn(group)
	h.mu.@lock()
	n := h.groups[group] or {
		h.mu.unlock()
		return none
	}
	if img.index < m.prev_index {
		h.mu.unlock()
		return none
	}
	term, conf := n.snapshot_meta(img.index) or {
		h.mu.unlock()
		return none
	}
	// §5.2 Mixed versions: the image carries no version, so one at or past the
	// newest version entry is followed by the version recorded again, which
	// the voter applies as it catches up (cx-platform-store#54)
	rec := h.version[group] or { 0 }
	if rec > grp_transfer_version && !n.records_version_past(img.index) {
		mut ln := h.groups[group] or {
			h.mu.unlock()
			return none
		}
		if _ := ln.record_conf('[group-version v=${rec}]'.bytes()) {
			ln.broadcast()
			h.kick_drain()
		}
	}
	h.mu.unlock()
	mut out := m
	out.prev_index = img.index
	out.prev_term = term
	out.snap_conf = conf
	out.snap_data = img.data
	return out
}

// void_waiters answers every waiter of `group` at or below `index` with
// not-leaseholder: an installed image took their entries' place (caller holds mu).
fn (mut h GroupHost) void_waiters(group string, index u64) {
	prefix := '${group}\x00'
	for key, mut w in h.waiters {
		if !key.starts_with(prefix) || key[prefix.len..].u64() > index {
			continue
		}
		w.mu.@lock()
		w.err = 'not-leaseholder 0'
		w.done = true
		w.mu.unlock()
		w.wake_up()
		h.waiters.delete(key)
		h.wterms.delete(key)
		h.kept.delete(key)
	}
}

// maybe_rewrite replaces the log by every group's hard state, snapshot point
// and live entries once compactions have left it mostly dead (log_bytes past
// rewrite_at and twice its live bytes). Called at the end of a drain, under io.
// The live bytes are the image's, built now: the figure the last rewrite
// recorded (live_bytes) is stale once a compaction has cut entries that image
// held — a rewrite taken while the log held many uncompacted entries would
// otherwise keep the next cut's dead prefix on media until the log doubled
// that image (cx-platform-store#77: 17.3 MB against the 16 MiB bound). One
// image per compaction: a log not yet twice its live bytes waits for the next.
//
// A delete's cut (erase_ask, cx-platform-store#179) forces the rewrite whatever the log's
// size: the cut entries' bytes leave the file before the delete is answered.
fn (mut h GroupHost) maybe_rewrite() ! {
	h.mu.@lock()
	want := h.erase_want
	forced := want > h.erase_done
	h.mu.unlock()
	if !forced && (!h.compacted || h.log_bytes < h.rewrite_at) {
		return
	}
	mut img := grp_log_magic.bytes()
	mut nck := map[string][]GrpCkpt{}
	h.mu.@lock()
	for name, n in h.groups {
		if n.released() {
			// a released prefix is read back from this log: it keeps every entry
			h.mu.unlock()
			if forced && !h.quiet {
				eprintln('cx store-serve[group]: a delete\'s log rewrite waits: group ${name} reads a released prefix back from this log')
			}
			return
		}
	}
	for name, n in h.groups {
		grp_log_record(mut img, grp_rec_hard(name, GrpHard{ term: n.term, vote: n.vote }))
		if n.snap_index > 0 {
			grp_log_record(mut img, grp_rec_snap(name, GrpSnapshot{
				index:   n.snap_index
				term:    n.snap_term
				conf:    n.snap_conf
				version: n.snap_version
			}))
		}
		for e in n.log {
			if e.index % grp_ckpt_every == 0 {
				nck[name] << GrpCkpt{
					index: e.index
					off:   img.len
				}
			}
			grp_log_record(mut img, grp_rec_entry(name, e))
		}
	}
	h.mu.unlock()
	if !forced && h.log_bytes < 2 * i64(img.len) {
		h.live_bytes = img.len
		h.compacted = false
		return
	}
	h.disk.replace(img)!
	h.mu.@lock()
	h.ckpts = nck.move()
	if forced {
		h.erase_done = want
	}
	h.mu.unlock()
	h.log_bytes = img.len
	h.live_bytes = img.len
	h.compacted = false
	h.rewrites++
}

// erase_ask — a delete's cut asks the next drain to rewrite the log now (maybe_rewrite)
pub fn (mut h GroupHost) erase_ask() {
	h.mu.@lock()
	h.erase_want++
	h.mu.unlock()
	h.kick_drain()
}

// erase_wait — every rewrite asked for so far has been written, within `timeout`
pub fn (mut h GroupHost) erase_wait(timeout time.Duration) bool {
	h.mu.@lock()
	want := h.erase_want
	h.mu.unlock()
	deadline := time.now().add(timeout)
	for {
		h.mu.@lock()
		done := h.erase_done >= want
		h.mu.unlock()
		if done {
			return true
		}
		if time.now() > deadline {
			return false
		}
		h.kick_drain()
		time.sleep(time.millisecond)
	}
	return false
}

fn grp_wkey(group string, index u64) string {
	return '${group}\x00${index}'
}

// settle answers the waiter of the entry at e.index (caller holds mu).
fn (mut h GroupHost) settle(group string, e GrpEntry, res string) {
	key := grp_wkey(group, e.index)
	mut w := h.waiters[key] or { return }
	want := h.wterms[key] or { 0 }
	h.waiters.delete(key)
	h.wterms.delete(key)
	h.kept.delete(key)
	w.mu.@lock()
	if want == e.term {
		w.result = res
	} else {
		w.err = 'not-leaseholder 0'
	}
	w.done = true
	w.mu.unlock()
	w.wake_up()
}

// ── the log file ──────────────────────────────────────────────────────────

fn grp_put_u32(mut b []u8, v u32) {
	b << u8(v)
	b << u8(v >> 8)
	b << u8(v >> 16)
	b << u8(v >> 24)
}

fn grp_put_u64(mut b []u8, v u64) {
	for i in 0 .. 8 {
		b << u8(v >> (8 * i))
	}
}

fn grp_put_bytes(mut b []u8, d []u8) {
	grp_put_u32(mut b, u32(d.len))
	b << d
}

struct GrpReader {
	d  []u8
	v2 bool // an entry carries its learners (a v2 batch; a log record, when present)
mut:
	at  int
	bad bool
}

fn (mut r GrpReader) u8_() u8 {
	if r.at + 1 > r.d.len {
		r.bad = true
		return 0
	}
	r.at++
	return r.d[r.at - 1]
}

fn (mut r GrpReader) u32_() u32 {
	if r.at + 4 > r.d.len {
		r.bad = true
		return 0
	}
	v := u32(r.d[r.at]) | (u32(r.d[r.at + 1]) << 8) | (u32(r.d[r.at + 2]) << 16) | (u32(r.d[r.at + 3]) << 24)
	r.at += 4
	return v
}

fn (mut r GrpReader) u64_() u64 {
	if r.at + 8 > r.d.len {
		r.bad = true
		return 0
	}
	mut v := u64(0)
	for i in 0 .. 8 {
		v |= u64(r.d[r.at + i]) << (8 * i)
	}
	r.at += 8
	return v
}

fn (mut r GrpReader) bytes_() []u8 {
	n := int(r.u32_())
	if r.bad || n < 0 || r.at + n > r.d.len {
		r.bad = true
		return []u8{}
	}
	r.at += n
	return r.d[r.at - n..r.at].clone()
}

fn grp_put_ids(mut b []u8, ids []u32) {
	grp_put_u32(mut b, u32(ids.len))
	for v in ids {
		grp_put_u32(mut b, v)
	}
}

fn (mut r GrpReader) ids_() []u32 {
	n := int(r.u32_())
	if r.bad || n > 1024 {
		r.bad = true
		return []u32{}
	}
	mut out := []u32{cap: n}
	for _ in 0 .. n {
		out << r.u32_()
	}
	return out
}

fn grp_put_entry(mut b []u8, e GrpEntry) {
	grp_put_u64(mut b, e.term)
	grp_put_u64(mut b, e.index)
	b << u8(int(e.kind))
	grp_put_bytes(mut b, e.data)
	grp_put_ids(mut b, e.conf.voters)
	grp_put_ids(mut b, e.conf.incoming)
	grp_put_ids(mut b, e.conf.learners)
}

fn (mut r GrpReader) entry_() GrpEntry {
	term := r.u64_()
	index := r.u64_()
	k := r.u8_()
	data := r.bytes_()
	voters := r.ids_()
	incoming := r.ids_()
	// learners (window 3) end the entry; a record written before has none
	learners := if r.at < r.d.len && r.v2 { r.ids_() } else { []u32{} }
	kind := match k {
		1 { GrpEntryKind.noop }
		2 { GrpEntryKind.config }
		else { GrpEntryKind.data }
	}

	return GrpEntry{
		term:  term
		index: index
		kind:  kind
		data:  data
		conf:  GrpConf{
			voters:   voters
			incoming: incoming
			learners: learners
		}
	}
}

fn grp_rec_hard(group string, hs GrpHard) []u8 {
	mut b := [u8(`H`)]
	grp_put_bytes(mut b, group.bytes())
	grp_put_u64(mut b, hs.term)
	grp_put_u32(mut b, hs.vote)
	return b
}

// grp_rec_snap: the log's prefix through s.index is gone (compacted, or a
// leader's image installed); the term and configuration there
fn grp_rec_snap(group string, s GrpSnapshot) []u8 {
	mut b := [u8(`S`)]
	grp_put_bytes(mut b, group.bytes())
	grp_put_u64(mut b, s.index)
	grp_put_u64(mut b, s.term)
	grp_put_ids(mut b, s.conf.voters)
	grp_put_ids(mut b, s.conf.incoming)
	grp_put_ids(mut b, s.conf.learners)
	// the version the prefix recorded (§5.2 Mixed versions); a record without
	// it (an earlier build) reads as 0
	grp_put_u32(mut b, s.version)
	return b
}

fn grp_rec_cut(group string, from u64) []u8 {
	mut b := [u8(`T`)]
	grp_put_bytes(mut b, group.bytes())
	grp_put_u64(mut b, from)
	return b
}

fn grp_rec_entry(group string, e GrpEntry) []u8 {
	mut b := [u8(`E`)]
	grp_put_bytes(mut b, group.bytes())
	grp_put_entry(mut b, e)
	return b
}

// grp_log_record frames one record: u32 length, u32 CRC-32 of the body, body.
fn grp_log_record(mut out []u8, body []u8) {
	grp_put_u32(mut out, u32(body.len))
	grp_put_u32(mut out, cxstore.crc32_ieee(body))
	out << body
}

// grp_log_read replays the log: per group, the newest hard state and the log
// with every cut applied. A torn or corrupt tail ends the replay there.
fn grp_log_read(path string) !map[string]GrpRestored {
	m, _ := grp_log_parse(os.read_bytes(path)!, path)!
	return m
}

// grp_log_parse is grp_log_read over the log's bytes (`path` names it in an
// error); it also answers how many leading bytes hold whole records.
fn grp_log_parse(data []u8, path string) !(map[string]GrpRestored, int) {
	if data.len < grp_log_magic.len || data[..grp_log_magic.len].bytestr() != grp_log_magic {
		return error('group log ${path}: not a group log')
	}
	mut out := map[string]GrpRestored{}
	mut at := grp_log_magic.len
	for at + 8 <= data.len {
		rs := at
		mut hr := GrpReader{
			d:  data
			at: at
		}
		n := int(hr.u32_())
		crc := hr.u32_()
		if n < 1 || hr.at + n > data.len {
			break
		}
		body := data[hr.at..hr.at + n]
		if cxstore.crc32_ieee(body) != crc {
			break
		}
		at = hr.at + n
		mut r := GrpReader{
			d:  body
			v2: true
		}
		kind := r.u8_()
		group := r.bytes_().bytestr()
		mut g := out[group] or { GrpRestored{} }
		if kind == u8(`H`) {
			g.hard = GrpHard{
				term: r.u64_()
				vote: r.u32_()
			}
		} else if kind == u8(`T`) {
			from := r.u64_()
			g.log = g.log.filter(it.index < from)
			g.ckpts = g.ckpts.filter(it.index < from)
		} else if kind == u8(`S`) {
			// the prefix through index is gone (window 3): compacted, or an image
			idx := r.u64_()
			term := r.u64_()
			voters := r.ids_()
			incoming := r.ids_()
			learners := r.ids_()
			ver := if r.at + 4 <= r.d.len { r.u32_() } else { u32(0) }
			if idx >= g.snap.index {
				// entries after it stay only if the log holds that index with its term
				keep := g.log.any(it.index == idx && it.term == term)
				g.log = if keep { g.log.filter(it.index > idx) } else { []GrpEntry{} }
				g.snap = GrpSnapshot{
					index: idx
					term:  term
					conf:  GrpConf{
						voters:   voters
						incoming: incoming
						learners: learners
					}
					// a later image never lowers the recorded version
					version: if ver > g.snap.version { ver } else { g.snap.version }
				}
				g.ckpts = g.ckpts.filter(it.index > idx)
			}
		} else if kind == u8(`E`) {
			e := r.entry_()
			next := if g.log.len > 0 { g.log.last().index + 1 } else { g.snap.index + 1 }
			if e.index == next {
				g.log << e
			} else if e.index > g.snap.index && e.index < next {
				// a re-written index without its cut record: the newer wins
				g.log = g.log.filter(it.index < e.index)
				g.log << e
			}
			if e.index > g.snap.index && e.index <= next {
				if e.index < next {
					g.ckpts = g.ckpts.filter(it.index < e.index)
				}
				if e.index % grp_ckpt_every == 0 {
					g.ckpts << GrpCkpt{
						index: e.index
						off:   i64(rs)
					}
				}
			}
		}
		if r.bad {
			break
		}
		out[group] = g
	}
	return out, at
}

// ── the wire ──────────────────────────────────────────────────────────────

pub struct GrpEnvelope {
pub:
	group string
	msg   GrpMsg
}

// grp_batch_v2 marks a v2 batch (window 3): entries carry their learners and a
// message ends with the snapshot fields. A v1 batch starts with its count. A
// v3 batch (window 9) is v2 with a head after the version byte: the sender's
// id, its declared max-offset, its HLC, its send time and the echo of the
// newest batch it took from the receiver (distributed_store.md §5.3). A v4
// batch (window 6) is v3 whose granted byte is a flags byte: bit 0 granted,
// bit 1 a vote request on a leaseholder transfer; message kind 7 is
// timeout-now (§5.2). A batch is written v4 only when one of its messages
// needs it.
const grp_batch_v2 = u32(0xFFFF_FFFF)

// GrpBatchHead — a v3 batch's head; from 0 means none (a v2 batch, or a test's).
pub struct GrpBatchHead {
pub:
	from          u32
	max_offset    i64
	hlc           GrpHlc
	sent          i64
	echo_sent     i64
	echo_received i64
}

pub fn grp_encode_batch(ms []GrpEnvelope) []u8 {
	return grp_encode_batch_head(GrpBatchHead{}, ms)
}

pub fn grp_encode_batch_head(head GrpBatchHead, ms []GrpEnvelope) []u8 {
	mut b := []u8{}
	grp_put_u32(mut b, grp_batch_v2)
	// v4 only when a message needs it (a timeout-now or a transfer's vote
	// request): a daemon not yet upgraded reads every other batch, so a
	// rolling upgrade keeps the group running
	v4 := ms.any(it.msg.kind == .timeout_now || it.msg.transfer)
	b << u8(if v4 { 4 } else { 3 })
	grp_put_u32(mut b, head.from)
	grp_put_u64(mut b, u64(head.max_offset))
	grp_put_u64(mut b, u64(head.hlc.wall))
	grp_put_u32(mut b, head.hlc.logical)
	grp_put_u64(mut b, u64(head.sent))
	grp_put_u64(mut b, u64(head.echo_sent))
	grp_put_u64(mut b, u64(head.echo_received))
	grp_put_u32(mut b, u32(ms.len))
	for gm in ms {
		m := gm.msg
		grp_put_bytes(mut b, gm.group.bytes())
		b << u8(int(m.kind))
		grp_put_u32(mut b, m.from)
		grp_put_u32(mut b, m.to)
		grp_put_u64(mut b, m.term)
		grp_put_u64(mut b, m.last_index)
		grp_put_u64(mut b, m.last_term)
		b << u8((if m.granted { 1 } else { 0 }) | (if m.transfer { 2 } else { 0 }))
		grp_put_u64(mut b, m.prev_index)
		grp_put_u64(mut b, m.prev_term)
		grp_put_u64(mut b, m.commit)
		grp_put_u64(mut b, m.round)
		b << u8(if m.ok { 1 } else { 0 })
		grp_put_u64(mut b, m.index)
		grp_put_u32(mut b, u32(m.entries.len))
		for e in m.entries {
			grp_put_entry(mut b, e)
		}
		grp_put_ids(mut b, m.snap_conf.voters)
		grp_put_ids(mut b, m.snap_conf.incoming)
		grp_put_ids(mut b, m.snap_conf.learners)
		grp_put_bytes(mut b, m.snap_data)
	}
	return b
}

pub fn grp_decode_batch(d []u8) ![]GrpEnvelope {
	_, out := grp_decode_batch_head(d)!
	return out
}

pub fn grp_decode_batch_head(d []u8) !(GrpBatchHead, []GrpEnvelope) {
	v2 := d.len >= 5 && d[0] == 0xFF && d[1] == 0xFF && d[2] == 0xFF && d[3] == 0xFF
	mut r := GrpReader{
		d:  d
		v2: v2
		at: if v2 { 5 } else { 0 }
	}
	if v2 && (d[4] < 2 || d[4] > 4) {
		return error('group batch: version ${d[4]}')
	}
	mut head := GrpBatchHead{}
	if v2 && d[4] >= 3 {
		head = GrpBatchHead{
			from:          r.u32_()
			max_offset:    i64(r.u64_())
			hlc:           GrpHlc{
				wall:    i64(r.u64_())
				logical: r.u32_()
			}
			sent:          i64(r.u64_())
			echo_sent:     i64(r.u64_())
			echo_received: i64(r.u64_())
		}
	}
	n := int(r.u32_())
	if n > 1 << 20 {
		return error('group batch: ${n} messages')
	}
	mut out := []GrpEnvelope{cap: n}
	for _ in 0 .. n {
		group := r.bytes_().bytestr()
		k := r.u8_()
		kind := match k {
			0 { GrpMsgKind.prevote }
			1 { GrpMsgKind.prevote_resp }
			2 { GrpMsgKind.vote }
			3 { GrpMsgKind.vote_resp }
			4 { GrpMsgKind.append }
			5 { GrpMsgKind.append_resp }
			6 { GrpMsgKind.snapshot }
			7 { GrpMsgKind.timeout_now }
			else { return error('group batch: message kind ${k}') }
		}

		from := r.u32_()
		to := r.u32_()
		term := r.u64_()
		last_index := r.u64_()
		last_term := r.u64_()
		flags := r.u8_()
		mut m := GrpMsg{
			kind:       kind
			from:       from
			to:         to
			term:       term
			last_index: last_index
			last_term:  last_term
			granted:    if v2 && d[4] >= 4 { flags & 1 == 1 } else { flags == 1 }
			transfer:   v2 && d[4] >= 4 && flags & 2 == 2
			prev_index: r.u64_()
			prev_term:  r.u64_()
			commit:     r.u64_()
			round:      r.u64_()
			ok:         r.u8_() == 1
			index:      r.u64_()
		}
		ne := int(r.u32_())
		if r.bad || ne > 1 << 20 {
			return error('group batch: malformed')
		}
		for _ in 0 .. ne {
			m.entries << r.entry_()
		}
		if v2 {
			m.snap_conf = GrpConf{
				voters:   r.ids_()
				incoming: r.ids_()
				learners: r.ids_()
			}
			m.snap_data = r.bytes_()
		}
		if r.bad {
			return error('group batch: malformed')
		}
		out << GrpEnvelope{
			group: group
			msg:   m
		}
	}
	return head, out
}
