module fabric

import cx
import sync
import code { bus_attr, bus_attr_int, is_err_value, render_canonical }

// cx-platform-fabric#5 (fabric.md §10.1 group tenure, §9.1 redelivery policy):
// on a placement mount a group's only offset store is its tenure stream, and
// a §9.1 policy kept its group state under the store's aliases, so a group
// subscription declaring one was refused there. The policy and the delivery
// count now ride the tenure record — `[tenure node= epoch= offset= lease-ms=
// max-deliveries= dlq= d-seq= d-attempts=]`, and the same four on
// `[tenure-release …]` — carried forward by every record a node appends (the
// stream keeps only its newest entry), so a group's policy, its count and its
// cursor move to another node together.

fn tp_server() &FabricServer {
	return &FabricServer{
		mu:      sync.new_mutex()
		node_id: 'n1'
	}
}

fn tp_tenure() &FsTenure {
	return &FsTenure{
		mu: sync.new_mutex()
	}
}

fn test_the_count_of_a_head_is_one_more_each_time_it_is_delivered_anew() {
	// no count yet: the first delivery
	n0, d0 := fs_tenure_count_next(0, 0, 1, 2)
	assert n0 == 1 && !d0
	// the same seq again: one more
	n1, d1 := fs_tenure_count_next(1, 1, 1, 2)
	assert n1 == 2 && !d1
	// another seq (the head moved): one
	n2, d2 := fs_tenure_count_next(1, 2, 2, 2)
	assert n2 == 1 && !d2
	// the count would pass max-deliveries: dead-letter, not delivered
	n3, d3 := fs_tenure_count_next(1, 2, 1, 2)
	assert n3 == 3 && d3
	n4, d4 := fs_tenure_count_next(7, 1, 7, 1)
	assert n4 == 2 && d4
	// max-deliveries 1: the first delivery is still made
	n5, d5 := fs_tenure_count_next(0, 0, 7, 1)
	assert n5 == 1 && !d5
}

fn test_a_tenure_record_carries_the_policy_and_the_count() {
	srv := tp_server()
	mut t := tp_tenure()
	t.pol_max = 2
	t.pol_dlq = 'jobs.dlq'
	t.d_seq = 5
	t.d_att = 1
	take := fs_tenure_record(srv, t, false, 7, 4).element()
	assert take.name == 'tenure', render_canonical(fs_tenure_record(srv, t, false, 7, 4))
	assert take.attr('node') == 'n1' && take.attr('epoch') == '7' && take.attr('offset') == '4'
	assert take.attr('lease-ms') == '${fs_tenure_lease_ms}'
	assert take.attr('max-deliveries') == '2' && take.attr('dlq') == 'jobs.dlq'
	assert take.attr('d-seq') == '5' && take.attr('d-attempts') == '1'
	rel := fs_tenure_record(srv, t, true, 7, 4).element()
	assert rel.name == 'tenure-release' && !rel.has_attr('lease-ms')
	assert rel.attr('offset') == '4'
	assert rel.attr('max-deliveries') == '2' && rel.attr('dlq') == 'jobs.dlq'
	assert rel.attr('d-seq') == '5' && rel.attr('d-attempts') == '1'
	// the gate's record: the count it names, the policy kept
	g := fs_tenure_record_with(srv, t, false, 7, 4, 5, 2).element()
	assert g.attr('d-seq') == '5' && g.attr('d-attempts') == '2' && g.attr('max-deliveries') == '2'
	// an offset at or past the counted seq leaves no count (the ack came, or
	// the entry was dead-lettered): the policy stays
	acked := fs_tenure_record(srv, t, false, 7, 5).element()
	assert acked.attr('max-deliveries') == '2' && acked.attr('dlq') == 'jobs.dlq'
	assert !acked.has_attr('d-seq') && !acked.has_attr('d-attempts')
}

fn test_a_tenure_record_of_a_group_with_no_policy_carries_none_of_it() {
	srv := tp_server()
	mut t := tp_tenure()
	t.d_seq = 5 // no policy, so no count either
	t.d_att = 1
	for release in [false, true] {
		r := fs_tenure_record(srv, t, release, 3, 2).element()
		for name in ['max-deliveries', 'dlq', 'd-seq', 'd-attempts'] {
			assert !r.has_attr(name), '${name} on a record of a group with no policy (release ${release})'
		}
		assert r.attr('node') == 'n1' && r.attr('epoch') == '3' && r.attr('offset') == '2'
	}
}

fn test_a_node_writes_the_policy_its_subscribers_declared_until_the_head_carries_one() {
	srv := tp_server()
	mut t := tp_tenure()
	t.want_max = 3
	t.want_dlq = 'w.dlq'
	first := fs_tenure_record(srv, t, false, 1, 0).element()
	assert first.attr('max-deliveries') == '3' && first.attr('dlq') == 'w.dlq'
	assert !first.has_attr('d-seq')
	// the head's policy is the group's: it is the one carried forward
	t.pol_max = 2
	t.pol_dlq = 'jobs.dlq'
	next := fs_tenure_record(srv, t, false, 1, 0).element()
	assert next.attr('max-deliveries') == '2' && next.attr('dlq') == 'jobs.dlq'
}

fn test_a_node_reads_the_policy_and_the_count_off_the_head_record() {
	mut t := tp_tenure()
	rec := cx.mk_element(cx.Element{
		name:  'tenure'
		attrs: [
			bus_attr('node', 'n2'),
			bus_attr_int('epoch', 9),
			bus_attr_int('offset', 4),
			bus_attr_int('lease-ms', 3000),
			bus_attr_int('max-deliveries', 2),
			bus_attr('dlq', 'jobs.dlq'),
			bus_attr_int('d-seq', 5),
			bus_attr_int('d-attempts', 2),
		]
	})
	fs_tenure_note_record(mut t, *rec.element())
	assert t.holder == 'n2' && t.epoch == 9 && t.offset == 4 && !t.released
	assert t.pol_max == 2 && t.pol_dlq == 'jobs.dlq'
	assert t.d_seq == 5 && t.d_att == 2
	// a release record: the same four, the epoch of the last take kept
	rel := cx.mk_element(cx.Element{
		name:  'tenure-release'
		attrs: [
			bus_attr('node', 'n2'),
			bus_attr_int('epoch', 9),
			bus_attr_int('offset', 4),
			bus_attr_int('max-deliveries', 2),
			bus_attr('dlq', 'jobs.dlq'),
			bus_attr_int('d-seq', 5),
			bus_attr_int('d-attempts', 2),
		]
	})
	mut u := tp_tenure()
	fs_tenure_note_record(mut u, *rel.element())
	assert u.released && u.holder == 'n2' && u.offset == 4
	assert u.pol_max == 2 && u.pol_dlq == 'jobs.dlq' && u.d_seq == 5 && u.d_att == 2
	// a head with no policy: none known, and no count
	plain := cx.mk_element(cx.Element{
		name:  'tenure'
		attrs: [
			bus_attr('node', 'n3'),
			bus_attr_int('epoch', 11),
			bus_attr_int('offset', 6),
			bus_attr_int('lease-ms', 3000),
		]
	})
	fs_tenure_note_record(mut u, *plain.element())
	assert !u.released && u.holder == 'n3' && u.epoch == 11 && u.offset == 6
	assert u.pol_max == 0 && u.pol_dlq == '' && u.d_seq == 0 && u.d_att == 0
}

fn test_what_one_node_writes_another_reads() {
	srv := tp_server()
	mut t := tp_tenure()
	t.pol_max = 2
	t.pol_dlq = 'jobs.dlq'
	for release in [false, true] {
		mut u := tp_tenure()
		fs_tenure_note_record(mut u, *fs_tenure_record_with(srv, t, release, 7, 4, 5, 2).element())
		assert u.holder == 'n1' && u.offset == 4 && u.released == release
		assert u.pol_max == 2 && u.pol_dlq == 'jobs.dlq' && u.d_seq == 5 && u.d_att == 2
	}
}

fn test_a_subscription_inherits_the_tenures_policy_and_a_conflicting_one_refuses() {
	mut t := tp_tenure()
	// nothing known, nothing declared: no policy
	m0, d0, _, ok0 := fs_tenure_policy_resolve(t, 'g', 0, '')
	assert ok0 && m0 == 0 && d0 == ''
	// nothing known: the declared one stands
	m1, d1, _, ok1 := fs_tenure_policy_resolve(t, 'g', 2, 'jobs.dlq')
	assert ok1 && m1 == 2 && d1 == 'jobs.dlq'
	t.pol_max = 2
	t.pol_dlq = 'jobs.dlq'
	// the head carries one: a subscription declaring nothing inherits it
	m2, d2, _, ok2 := fs_tenure_policy_resolve(t, 'g', 0, '')
	assert ok2 && m2 == 2 && d2 == 'jobs.dlq'
	// the same one again: taken
	m3, d3, _, ok3 := fs_tenure_policy_resolve(t, 'g', 2, 'jobs.dlq')
	assert ok3 && m3 == 2 && d3 == 'jobs.dlq'
	// another limit, or another destination: refused, naming both
	for dlq in ['jobs.dlq', 'other.dlq'] {
		max := if dlq == 'jobs.dlq' { i64(3) } else { i64(2) }
		_, _, e, ok := fs_tenure_policy_resolve(t, 'g', max, dlq)
		assert !ok && is_err_value(e)
		msg := render_canonical(e)
		assert msg.contains('E_FABRIC_POLICY') && msg.contains('already carries')
			&& msg.contains('conflicting redeclaration'), msg
	}
	// a subscriber of this node declared one and the head carries none yet:
	// a sibling here declaring another is refused the same way
	mut w := tp_tenure()
	w.want_max = 2
	w.want_dlq = 'jobs.dlq'
	m4, d4, _, ok4 := fs_tenure_policy_resolve(w, 'g', 0, '')
	assert ok4 && m4 == 2 && d4 == 'jobs.dlq'
	_, _, _, ok5 := fs_tenure_policy_resolve(w, 'g', 5, 'jobs.dlq')
	assert !ok5
}

// A rolling upgrade runs two binaries on one tenure stream, and the stream
// keeps only its newest entry: a record a newer binary wrote with an
// attribute this one does not know must not lose it when this node renews,
// commits or releases — every record carries the head's unknown attributes
// forward as they were.
fn test_an_attribute_this_binary_does_not_know_is_carried_forward() {
	srv := tp_server()
	mut t := tp_tenure()
	head := cx.mk_element(cx.Element{
		name:  'tenure'
		attrs: [
			bus_attr('node', 'n2'),
			bus_attr_int('epoch', 9),
			bus_attr_int('offset', 4),
			bus_attr_int('lease-ms', 3000),
			bus_attr_int('max-deliveries', 2),
			bus_attr('dlq', 'jobs.dlq'),
			bus_attr('later-a', 'x1'),
			bus_attr_int('later-b', 7),
		]
	})
	fs_tenure_note_record(mut t, *head.element())
	for release in [false, true] {
		e := *fs_tenure_record_with(srv, t, release, 10, 5, 0, 0).element()
		assert e.attr('later-a') == 'x1', render_canonical(fs_tenure_record_with(srv, t, release, 10, 5, 0, 0))
		assert e.attr('later-b').i64() == 7
		// what this binary knows is its own, once each
		assert e.attr('node') == 'n1' && e.attr('epoch').i64() == 10 && e.attr('offset').i64() == 5
		assert e.attr('max-deliveries').i64() == 2 && e.attr('dlq') == 'jobs.dlq'
		for name in ['node', 'epoch', 'offset', 'max-deliveries', 'dlq', 'later-a', 'later-b'] {
			assert e.attrs.filter(it.name == name).len == 1, name
		}
		// and a node reading that record carries them on again
		mut u := tp_tenure()
		fs_tenure_note_record(mut u, e)
		e2 := *fs_tenure_record_with(srv, u, false, 11, 5, 0, 0).element()
		assert e2.attr('later-a') == 'x1' && e2.attr('later-b').i64() == 7
	}
	// a head that carries none: nothing is made up, and what an earlier head carried is gone with it
	plain := cx.mk_element(cx.Element{
		name:  'tenure'
		attrs: [
			bus_attr('node', 'n3'),
			bus_attr_int('epoch', 11),
			bus_attr_int('offset', 6),
			bus_attr_int('lease-ms', 3000),
		]
	})
	fs_tenure_note_record(mut t, *plain.element())
	e3 := *fs_tenure_record_with(srv, t, false, 12, 6, 0, 0).element()
	assert e3.attr('later-a') == '' && e3.attr('later-b') == ''
	assert e3.attrs.len == 4
}
