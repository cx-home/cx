module fabric

import sync

// cx-platform-fabric#5 (fabric.md §10.1 followers): a follower's waiting read
// saw the stream up to `seen`, but the pump it queued read a voter that had
// not applied those entries yet (the mount handle reads at the replica
// profile), so a subscription that could take them was sent nothing. The
// follower then waited out its whole wait-ms (1000) for an entry past
// `seen` before it pumped again, and when the publishes had stopped the
// tail waited a second or more: the one-group delivery lag p99 of 1.0-2.7 s
// on 2 and 3 nodes (store-epic-2-46 / -51 / -55), against 35-49 ms before.
// fs_follow_wait_locked names the follower's next wait: a short one while a
// subscription on the stream is behind what the follower saw and could be
// sent an entry; the full wait-ms otherwise.

fn fw_server() &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.mounts['t'] = &FsMount{
		tenant: 't'
	}
	return srv
}

fn test_a_follower_waits_the_full_wait_when_every_subscription_has_what_it_saw() {
	mut srv := fw_server()
	srv.subs[1] = &FsSub{
		id:     1
		tenant: 't'
		stream: 'orders'
		active: true
		cursor: 5 // next to scan: 1..4 sent
	}
	assert fs_follow_wait_locked(srv, 't', 'orders', 4) == fs_follow_wait_ms
	// nothing on the stream at all
	assert fs_follow_wait_locked(srv, 't', 'other', 4) == fs_follow_wait_ms
}

fn test_a_follower_waits_briefly_while_a_subscription_is_behind_what_it_saw() {
	mut srv := fw_server()
	srv.subs[1] = &FsSub{
		id:     1
		tenant: 't'
		stream: 'orders'
		active: true
		cursor: 3 // 3 and 4 seen by the follower, not sent
	}
	assert fs_follow_wait_locked(srv, 't', 'orders', 4) == fs_follow_behind_wait_ms
	assert fs_follow_behind_wait_ms.int() >= 1 && fs_follow_behind_wait_ms.int() <= 20
	// another tenant's stream of the same name is not this one
	assert fs_follow_wait_locked(srv, 'u', 'orders', 4) == fs_follow_wait_ms
}

fn test_a_subscription_that_cannot_be_sent_more_does_not_shorten_the_wait() {
	mut srv := fw_server()
	// inactive
	srv.subs[1] = &FsSub{
		id:     1
		tenant: 't'
		stream: 'orders'
		cursor: 1
	}
	// a windowed observer at zero credits: its credit frame pumps it
	srv.subs[2] = &FsSub{
		id:      2
		tenant:  't'
		stream:  'orders'
		active:  true
		cursor:  1
		window:  4
		credits: 0
	}
	// a group subscriber with its pending window full: its ack pumps it
	srv.subs[3] = &FsSub{
		id:       3
		tenant:   't'
		stream:   'orders'
		group:    'g'
		active:   true
		cursor:   1
		window:   2
		inflight: [i64(1), 2]
	}
	srv.assigns[fs_assign_key('t', 'orders', 'g')] = 3
	// a group sibling that does not hold the group's assignment
	srv.subs[4] = &FsSub{
		id:     4
		tenant: 't'
		stream: 'orders'
		group:  'g'
		active: true
		cursor: 1
	}
	assert fs_follow_wait_locked(srv, 't', 'orders', 4) == fs_follow_wait_ms
	// the holder's ack frees its window: now it is behind and sendable
	mut holder := srv.subs[3] or { panic('no subscription 3') }
	holder.inflight = []i64{}
	assert fs_follow_wait_locked(srv, 't', 'orders', 4) == fs_follow_behind_wait_ms
}

fn test_a_group_subscriber_on_a_placement_mount_counts_only_while_its_node_holds_the_tenure() {
	mut srv := fw_server()
	mut mount := srv.mounts['t'] or { panic('no mount') }
	mount.placed = true
	srv.subs[3] = &FsSub{
		id:     3
		tenant: 't'
		stream: 'orders'
		group:  'g'
		active: true
		cursor: 1
	}
	key := fs_assign_key('t', 'orders', 'g')
	srv.assigns[key] = 3
	srv.tenures[key] = &FsTenure{
		mu: sync.new_mutex()
	}
	assert fs_follow_wait_locked(srv, 't', 'orders', 4) == fs_follow_wait_ms
	mut t := srv.tenures[key] or { panic('no tenure') }
	t.held = true
	assert fs_follow_wait_locked(srv, 't', 'orders', 4) == fs_follow_behind_wait_ms
}
