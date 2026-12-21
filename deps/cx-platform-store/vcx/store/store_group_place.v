module store

import crypto.sha256
import cx
import sync

// store_group_place.v — a replication group's placement policy
// (distributed_store.md §5.2 Zones and regions; cx-platform-store#18
// window 6): `survive=zone` keeps every voter in one region with the voters
// outside any one zone a majority; `survive=region` keeps the voters outside
// any one region a majority. Learners carry a zone and a region too and
// count towards no quorum.

// grp_placement_check — `voting` (ids from `known`) as the group's voters
// under the policy `survive`; an error naming the rule it breaks. Every
// entry of `known` (voters, learners, voters to come) needs a zone and a
// region once a policy is named.
pub fn grp_placement_check(survive string, known []XspGroupVoter, voting []u32) ! {
	if survive == '' {
		return
	}
	if survive !in ['zone', 'region'] {
		return error('placement: survive= is zone or region, got `${survive}`')
	}
	for v in known {
		if v.zone == '' || v.region == '' {
			return error('placement: survive=${survive} needs zone= and region= on every voter and learner; ${v.id} lacks one')
		}
	}
	mut zone := map[string]int{}
	mut region := map[string]int{}
	for id in voting {
		v := known.filter(it.id == id)
		if v.len == 0 {
			return error('placement: voter ${id} is not one the group knows')
		}
		zone['${v[0].region}/${v[0].zone}']++
		region[v[0].region]++
	}
	n := voting.len
	if survive == 'zone' {
		if region.len != 1 {
			return error('placement: survive=zone keeps every voter in one region; the voters are in ${region.len} (${grp_place_counts(region)})')
		}
		for z, c in zone {
			if 2 * (n - c) <= n {
				return error('placement: survive=zone needs the voters outside any one zone to be a majority; losing zone ${z.all_after('/')} (${c} of ${n} voters) leaves no quorum')
			}
		}
		return
	}
	for r, c in region {
		if 2 * (n - c) <= n {
			return error('placement: survive=region needs the voters outside any one region to be a majority; losing region ${r} (${c} of ${n} voters) leaves no quorum')
		}
	}
}

fn grp_place_counts(m map[string]int) string {
	mut keys := m.keys()
	keys.sort()
	return keys.map('${it}: ${m[it]}').join(', ')
}

// ── placement and routing (distributed_store.md §5.4; cx-private#784 S4) ──

// the placement journal: stream cx:placement of tenant system, replicated
// by the group named placement
pub const grp_placement_group = 'placement'
pub const grp_placement_tenant = 'system'
pub const grp_placement_stream = 'cx:placement'

// grp_slot — an aggregate's slot: the first 8 bytes of SHA-256 over its
// tenant, a 0x00 byte and its stream key, big-endian, modulo 2^b
pub fn grp_slot(tenant string, stream string, b u32) u64 {
	mut data := tenant.bytes()
	data << u8(0)
	data << grp_stream_key(stream).bytes()
	d := sha256.sum(data)
	mut v := u64(0)
	for i in 0 .. 8 {
		v = (v << 8) | u64(d[i])
	}
	return if b >= 64 { v } else { v & ((u64(1) << b) - 1) }
}

pub struct GrpRange {
pub:
	from  u64
	to    u64
	group string
}

// GrpPlacement — the placement journal folded: the slot map, the
// overrides, each group's voters, and the position (the stream's seq)
@[heap]
pub struct GrpPlacement {
pub mut:
	mu        &sync.Mutex = sync.new_mutex()
	pos       i64
	b         u32
	ranges    []GrpRange
	overrides map[string]string // '<tenant>\x00<stream>' -> group
	voters    map[string][]string
	moves     map[string]GrpMove // '<tenant>\x00<stream>' -> its last move's last step
	// every substrate an aggregate touched and still holds (cx-private#2035):
	// '<tenant>\x00<stream>\x00<kind>\x00<id>' -> true
	substrates map[string]bool
	// shred reach (cx-private#2035 row D3, the design §4.9):
	// '<tenant>\x00<stream>\x00<erasure>' -> the erasure's start (unix seconds)
	shreds map[string]i64
	// the same key -> the substrates in reach at the start, each '<kind>\x00<id>'
	scope map[string][]string
	// '<tenant>\x00<stream>\x00<erasure>\x00<kind>\x00<id>' -> destroyed | held
	reports map[string]string
	// the same key -> true: the substrate was alerted overdue (24 h, no report)
	overdue map[string]bool
	// cluster membership (cx-private#2036 slice S7): node id -> its record,
	// folded from [node op=init|join|rotate|leave …]; a node that left keeps
	// its record so its name is never reused
	nodes map[string]PlaceNode
}

// GrpMove — the last step a move of an aggregate recorded (§5.4)
pub struct GrpMove {
pub:
	id    string
	kind  string
	group string // a replica move's group
	from  string
	to    string
	step  string
}

// fold applies one placement entry's event at position `seq`
pub fn (mut p GrpPlacement) fold(seq i64, ev cx.Element) {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	// an entry at or before the position is folded already: two folds that
	// read the journal from one position deliver it twice, and folding it again
	// would put an older slot map or a dropped override back (row D2)
	if seq <= p.pos {
		return
	}
	match ev.name {
		'slot-map' {
			p.b = ev.attr('b').u32()
			p.ranges = []GrpRange{}
			p.voters = map[string][]string{}
			for it in ev.items {
				if !it.is_element() {
					continue
				}
				e := it.element()
				if e.name == 'range' {
					p.ranges << GrpRange{
						from:  e.attr('from').u64()
						to:    e.attr('to').u64()
						group: e.attr('group')
					}
				} else if e.name == 'group' {
					p.voters[e.attr('name')] = e.attr('voters').fields()
				}
			}
		}
		'override' {
			p.overrides['${ev.attr('tenant')}\x00${grp_stream_key(ev.attr('stream'))}'] =
				ev.attr('group')
		}
		'move' {
			key := if ev.attr('kind') == 'replica' {
				'replica\x00${ev.attr('group')}'
			} else {
				'${ev.attr('tenant')}\x00${grp_stream_key(ev.attr('stream'))}'
			}
			p.moves[key] = GrpMove{
				id:    ev.attr('id')
				kind:  ev.attr('kind')
				group: ev.attr('group')
				from:  ev.attr('from')
				to:    ev.attr('to')
				step:  ev.attr('step')
			}
		}
		'override-drop' {
			p.overrides.delete('${ev.attr('tenant')}\x00${grp_stream_key(ev.attr('stream'))}')
		}
		'substrate' {
			p.substrates[grp_substrate_key(ev)] = true
		}
		'substrate-gone' {
			p.substrates.delete(grp_substrate_key(ev))
		}
		'shred-start' {
			k := grp_shred_key(ev)
			if k !in p.shreds {
				p.shreds[k] = ev.attr('at').i64()
				pre := '${ev.attr('tenant')}\x00${grp_stream_key(ev.attr('stream'))}\x00'
				mut sc := p.substrates.keys().filter(it.starts_with(pre)).map(it[pre.len..])
				sc.sort()
				p.scope[k] = sc
			}
		}
		'shred-report' {
			p.reports['${grp_shred_key(ev)}\x00${ev.attr('kind')}\x00${ev.attr('id')}'] =
				ev.attr('status')
		}
		'node' {
			p.fold_node(ev)
		}
		'shred-overdue' {
			p.overdue['${grp_shred_key(ev)}\x00${ev.attr('kind')}\x00${ev.attr('id')}'] = true
		}
		else {}
	}

	if seq > p.pos {
		p.pos = seq
	}
}

// group_for answers the group an aggregate is routed to: its override's,
// else its slot's; '' when the placement names none
pub fn (mut p GrpPlacement) group_for(tenant string, stream string) string {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	if g := p.overrides['${tenant}\x00${grp_stream_key(stream)}'] {
		return g
	}
	if p.ranges.len == 0 {
		return ''
	}
	s := grp_slot(tenant, stream, p.b)
	for r in p.ranges {
		if s >= r.from && s <= r.to {
			return r.group
		}
	}
	return ''
}

// places answers whether `group` is one the slot map or an override routes
// to (a group outside the map takes whole tenants, §5.2)
pub fn (mut p GrpPlacement) places(group string) bool {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	return p.ranges.any(it.group == group) || group in p.overrides.values()
}

// move_in_flight answers the aggregate's move whose last step is not `done`
pub fn (mut p GrpPlacement) move_in_flight(tenant string, stream string) ?GrpMove {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	m := p.moves['${tenant}\x00${grp_stream_key(stream)}'] or { return none }
	return if m.step == 'done' { none } else { m }
}

// replica_in_flight answers the group's replica move whose last step is not `done`
pub fn (mut p GrpPlacement) replica_in_flight(group string) ?GrpMove {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	m := p.moves['replica\x00${group}'] or { return none }
	return if m.step == 'done' { none } else { m }
}

// replicas_in_flight — every replica move whose last step is not `done`
pub fn (mut p GrpPlacement) replicas_in_flight() []GrpMove {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	mut out := []GrpMove{}
	for k, m in p.moves {
		if k.starts_with('replica\x00') && m.step != 'done' {
			out << m
		}
	}
	return out
}

// slot_map_text renders the slot map, `b` and the ranges as they stand,
// with group `group`'s voters replaced by `voters` (none when `group` is '')
pub fn (mut p GrpPlacement) slot_map_text(b u32, ranges []GrpRange, group string, voters []string) string {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	mut t := '[slot-map b="${b}"'
	for r in ranges {
		t += ' [range from="${r.from}" to="${r.to}" group="${r.group}"]'
	}
	mut names := p.voters.keys()
	names.sort()
	for n in names {
		vs := if n == group { voters } else { p.voters[n] or { []string{} } }
		t += ' [group name="${n}" voters="${vs.join(' ')}"]'
	}
	return t + ']'
}

// text renders the whole folded placement canonically: the position, the
// slot map with each group's voters, the overrides, each move's last step and
// each aggregate's substrates,
// every set in sorted order — two folds of one history render the same bytes
// (cx-private#784 row D2)
pub fn (mut p GrpPlacement) text() string {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	mut t := '[placement pos="${p.pos}" b="${p.b}"'
	for r in p.ranges {
		t += ' [range from="${r.from}" to="${r.to}" group="${r.group}"]'
	}
	mut names := p.voters.keys()
	names.sort()
	for n in names {
		vs := p.voters[n] or { []string{} }
		t += ' [group name="${n}" voters="${vs.join(' ')}"]'
	}
	mut oks := p.overrides.keys()
	oks.sort()
	for k in oks {
		ts := k.split_nth('\x00', 2)
		st := if ts.len > 1 { ts[1] } else { '' }
		t += ' [override tenant="${ts[0]}" stream="${st}" group="${p.overrides[k] or { '' }}"]'
	}
	mut mks := p.moves.keys()
	mks.sort()
	for k in mks {
		m := p.moves[k] or { continue }
		t += ' [move id="${m.id}" kind="${m.kind}" group="${m.group}" from="${m.from}" to="${m.to}" step="${m.step}"]'
	}
	mut sks := p.substrates.keys()
	sks.sort()
	for k in sks {
		f := k.split('\x00')
		if f.len == 4 {
			t += ' [substrate tenant="${f[0]}" stream="${f[1]}" kind="${f[2]}" id="${f[3]}"]'
		}
	}
	mut eks := p.shreds.keys()
	eks.sort()
	for k in eks {
		f := k.split('\x00')
		if f.len == 3 {
			sc := p.scope[k] or { []string{} }
			t += ' [shred-start tenant="${f[0]}" stream="${f[1]}" erasure="${f[2]}" at="${p.shreds[k] or {
				0
			}}" scope="${sc.map(it.replace('\x00', ' ')).join(',')}"]'
		}
	}
	mut rks := p.reports.keys()
	rks.sort()
	for k in rks {
		f := k.split('\x00')
		if f.len == 5 {
			t += ' [shred-report tenant="${f[0]}" stream="${f[1]}" erasure="${f[2]}" kind="${f[3]}" id="${f[4]}" status="${p.reports[k] or {
				''
			}}"]'
		}
	}
	t += p.nodes_text()
	mut vks := p.overdue.keys()
	vks.sort()
	for k in vks {
		f := k.split('\x00')
		if f.len == 5 {
			t += ' [shred-overdue tenant="${f[0]}" stream="${f[1]}" erasure="${f[2]}" kind="${f[3]}" id="${f[4]}"]'
		}
	}
	return t + ']'
}

// map_of — the slot map's `b`, its ranges, and the groups it names
pub fn (mut p GrpPlacement) map_of() (u32, []GrpRange, []string) {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	mut names := p.voters.keys()
	names.sort()
	return p.b, p.ranges.clone(), names
}

pub fn (mut p GrpPlacement) position() i64 {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	return p.pos
}

pub fn (mut p GrpPlacement) group_voters(group string) []string {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	return p.voters[group] or { []string{} }
}

// grp_placement_event finds the placement entry's event element
fn grp_placement_event(entry cx.Node) ?cx.Element {
	if !entry.is_element() {
		return none
	}
	e := entry.element()
	if e.name in ['slot-map', 'override', 'override-drop', 'move', 'substrate', 'substrate-gone',
		'shred-start', 'shred-report', 'shred-overdue', 'node'] {
		return *e
	}
	for it in e.items {
		if found := grp_placement_event(it) {
			return found
		}
	}
	return none
}

// grp_placement_fold_journal folds every entry of journal `h`'s placement
// stream after `p`'s position
fn grp_placement_fold_journal(mut p GrpPlacement, h cx.Node) {
	from := p.position() + 1
	// through the journal's own dispatch: a replicated handle reads over the
	// store wire (the client's), a local one from its store (a daemon's)
	r := journal_stdlib_builtin_op('journal-since', [h, cx.mk_int(from),
		store_str(grp_placement_stream)]) or { return }
	for n in grp_seq_items(r) {
		if !n.is_element() || n.element().name != 'entry' {
			continue
		}
		seq := jrn_entry_attr(n.element(), 'seq').i64()
		if ev := grp_placement_event(n) {
			p.fold(seq, ev)
		}
	}
}

// ── substrates (cx-private#2035; the design §4.4 / §4.9) ──

// grp_substrate_el — a [substrate …] or [substrate-gone …] entry of the
// placement journal: aggregate `tenant`/`stream` touched (or no longer holds)
// the substrate `kind` (node, moved-from, cold, replica) named `id`
pub fn grp_substrate_el(name string, tenant string, stream string, kind string, id string) cx.Node {
	return grp_el(name, {
		'tenant': tenant
		'stream': stream
		'kind':   kind
		'id':     id
	})
}

fn grp_substrate_key(ev cx.Element) string {
	return '${ev.attr('tenant')}\x00${grp_stream_key(ev.attr('stream'))}\x00${ev.attr('kind')}\x00${ev.attr('id')}'
}

// substrates_of — the substrates aggregate `tenant`/`stream` holds, each as
// '<kind> <id>', sorted
pub fn (mut p GrpPlacement) substrates_of(tenant string, stream string) []string {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	pre := '${tenant}\x00${grp_stream_key(stream)}\x00'
	mut out :=
		p.substrates.keys().filter(it.starts_with(pre)).map(it[pre.len..].replace('\x00', ' '))
	out.sort()
	return out
}
