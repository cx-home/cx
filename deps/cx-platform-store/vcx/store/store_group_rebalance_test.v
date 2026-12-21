module store

// store_group_rebalance_test.v — the rebalancer's plan (distributed_store.md
// §5.4 The rebalancer; cx-platform-store#18 window 10 slice 3) and a group's
// rate, without daemons; the four-daemon run is in vcx/tests/store_group_test.v.

fn rb_plan(load_in map[u32]i64, zones map[u32]string, sizes map[string]i64, members map[string][]u32, survive map[string]string, tol f64, bytes i64, moves int) (map[u32]i64, []GrpPlanMove) {
	mut load := load_in.clone()
	mut names := sizes.keys()
	names.sort()
	_, plan := grp_rebalance_plan(mut load, zones, names, sizes, members, survive, tol, bytes, moves)
	return load, plan
}

fn rb_loads(nodes []u32, sizes map[string]i64, members map[string][]u32) map[u32]i64 {
	mut load := map[u32]i64{}
	for n in nodes {
		load[n] = 0
	}
	for g, ms in members {
		for m in ms {
			load[m] += sizes[g]
		}
	}
	return load
}

// Three nodes hold g1 and g2 (100 each), a fourth none: the mean is 150; the
// heaviest node (the first of the three) gives a group to the empty node;
// then no move lowers the heavier of two nodes (200 against 100 + 100), and
// the plan ends with one move.
fn test_the_plan_moves_a_group_to_the_empty_node_and_stops_when_no_move_helps() {
	sizes := {
		'g1': i64(100)
		'g2': i64(100)
	}
	members := {
		'g1': [u32(1), 2, 3]
		'g2': [u32(1), 2, 3]
	}
	load, plan := rb_plan(rb_loads([u32(1), 2, 3, 4], sizes, members), map[u32]string{}, sizes,
		members, map[string]string{}, 0.1, 0, 0)
	assert plan.len == 1, '${plan}'
	assert plan[0].from == 1 && plan[0].to == 4 && plan[0].bytes == 100
	assert load[1] == 100 && load[4] == 100 && load[2] == 200 && load[3] == 200
}

// Nodes within the tolerance of the mean: nothing to move. Loads 140, 160,
// 160, 20 (mean 120): at a tolerance of 0.1 (132) the first heaviest node
// gives g2, which leaves it at the mean, to the empty one; at 0.5 (180)
// nothing moves.
fn test_the_plan_is_empty_within_the_tolerance() {
	sizes := {
		'g1': i64(100)
		'g2': i64(40)
		'g3': i64(20)
	}
	members := {
		'g1': [u32(1), 2, 3]
		'g2': [u32(1), 2, 3]
		'g3': [u32(2), 3, 4]
	}
	_, p1 := rb_plan(rb_loads([u32(1), 2, 3, 4], sizes, members), map[u32]string{}, sizes, members,
		map[string]string{}, 0.1, 0, 0)
	assert p1.len == 1 && p1[0].group == 'g2' && p1[0].from == 2 && p1[0].to == 4, '${p1}'
	_, p2 := rb_plan(rb_loads([u32(1), 2, 3, 4], sizes, members), map[u32]string{}, sizes, members,
		map[string]string{}, 0.5, 0, 0)
	assert p2.len == 0, '${p2}'
}

// A group naming survive= moves only to a node of the leaving node's zone and
// region. Three nodes hold g1 (survive=zone) and g2 (none), 100 each, a
// fourth none: with node 4 in a zone of its own only g2 may go to it; with
// node 4 in node 1's zone g1, the first group, goes.
fn test_the_plan_keeps_a_surviving_group_in_its_zone() {
	sizes := {
		'g1': i64(100)
		'g2': i64(100)
	}
	members := {
		'g1': [u32(1), 2, 3]
		'g2': [u32(1), 2, 3]
	}
	survive := {
		'g1': 'zone'
		'g2': ''
	}
	other := {
		u32(1): 'a/us'
		u32(2): 'b/us'
		u32(3): 'c/us'
		u32(4): 'd/us'
	}
	_, p1 := rb_plan(rb_loads([u32(1), 2, 3, 4], sizes, members), other, sizes, members, survive,
		0.1, 0, 0)
	assert p1.len == 1 && p1[0].group == 'g2' && p1[0].from == 1 && p1[0].to == 4, '${p1}'
	same := {
		u32(1): 'a/us'
		u32(2): 'b/us'
		u32(3): 'c/us'
		u32(4): 'a/us'
	}
	_, p2 := rb_plan(rb_loads([u32(1), 2, 3, 4], sizes, members), same, sizes, members, survive,
		0.1, 0, 0)
	assert p2.len == 1 && p2[0].group == 'g1' && p2[0].from == 1 && p2[0].to == 4, '${p2}'
}

// The budget: no move larger than the bytes left, no more moves than allowed.
fn test_the_plan_keeps_within_its_budget() {
	sizes := {
		'g1': i64(100)
		'g2': i64(100)
		'g3': i64(100)
	}
	members := {
		'g1': [u32(1), 2, 3]
		'g2': [u32(1), 2, 3]
		'g3': [u32(1), 2, 3]
	}
	nodes := [u32(1), 2, 3, 4, 5, 6]
	_, all := rb_plan(rb_loads(nodes, sizes, members), map[u32]string{}, sizes, members, map[string]string{},
		0.1, 0, 0)
	assert all.len == 3, '${all}'
	_, one := rb_plan(rb_loads(nodes, sizes, members), map[u32]string{}, sizes, members, map[string]string{},
		0.1, 0, 1)
	assert one.len == 1
	_, nothing := rb_plan(rb_loads(nodes, sizes, members), map[u32]string{}, sizes, members, map[string]string{},
		0.1, 99, 0)
	assert nothing.len == 0, 'no group fits 99 bytes'
	_, two := rb_plan(rb_loads(nodes, sizes, members), map[u32]string{}, sizes, members, map[string]string{},
		0.1, 200, 0)
	assert two.len == 2 && two.all(it.bytes == 100), '${two}'
}

fn test_a_rate_counts_the_last_minute() {
	mut r := GrpRate{}
	r.add(3)
	r.add(2)
	assert r.per_min() == 5
}
