module fabric

import sync
import time

// cx-platform-fabric#31: a tenure loop whose last local subscriber left
// released the tenure and ended; the next subscriber of the group on the same
// node started a new loop, which opened a journal handle of its own and
// routed its first read through the placement group before it could take —
// about 400 ms between the subscribe and the take on every one of 800 group
// drains at box-2 load1 17, and past the 3000 ms of a drain's receive at load1
// 25 ('D 109 0 ACKERR 3504'). The loop now lingers after its release with
// its key and its handle (fs_tenure_linger): a subscriber that comes back in
// that time is this loop's again.

fn tl_server(live bool) &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.mounts['t'] = &FsMount{
		tenant: 't'
		placed: true
	}
	if live {
		srv.subs[1] = &FsSub{
			id:     1
			tenant: 't'
			stream: 'jobs'
			group:  'g'
			active: true
		}
	}
	srv.tenures[fs_assign_key('t', 'jobs', 'g')] = fs_tenure_new()
	return srv
}

@[heap]
struct TlStamp {
mut:
	ns i64
}

const tl_wake_ms = i64(40)

// a subscriber of the group coming back ends the linger at once (its
// subscribe pokes the tenure's wake), five times
fn test_a_subscriber_coming_back_ends_the_linger() {
	mut late := []i64{}
	for _ in 0 .. 5 {
		mut srv := tl_server(false)
		mut came := &TlStamp{}
		spawn fn [mut srv, mut came] () {
			time.sleep(30 * time.millisecond)
			srv.mu.@lock()
			srv.subs[2] = &FsSub{
				id:     2
				tenant: 't'
				stream: 'jobs'
				group:  'g'
				active: true
			}
			came.ns = i64(time.sys_mono_now())
			fs_subs_moved_locked(mut srv)
			srv.mu.unlock()
		}()
		back := fs_tenure_linger(mut srv, 't', 'jobs', 'g', 3000)
		t1 := i64(time.sys_mono_now())
		assert back, 'the linger saw the subscriber come back'
		assert came.ns > 0
		late << (t1 - came.ns) / 1_000_000
	}
	for ms in late {
		assert ms < tl_wake_ms, 'the linger ended ${late} ms after the subscriber came (bound ${tl_wake_ms} each)'
	}
}

// with no subscriber the linger runs out (false), without spinning
fn test_the_linger_runs_out_without_a_subscriber() {
	mut srv := tl_server(false)
	t0 := time.sys_mono_now()
	back := fs_tenure_linger(mut srv, 't', 'jobs', 'g', 500)
	ms := i64(time.sys_mono_now() - t0) / 1_000_000
	assert !back
	assert ms >= 490, 'it lingered ${ms} ms of 500'
}

// a subscriber of another group, or one already gone, does not end it
fn test_another_groups_subscriber_does_not_end_the_linger() {
	mut srv := tl_server(false)
	spawn fn [mut srv] () {
		time.sleep(30 * time.millisecond)
		srv.mu.@lock()
		srv.subs[3] = &FsSub{
			id:     3
			tenant: 't'
			stream: 'jobs'
			group:  'h'
			active: true
		}
		srv.subs[4] = &FsSub{
			id:     4
			tenant: 't'
			stream: 'jobs'
			group:  'g'
			active: false
		}
		fs_subs_moved_locked(mut srv)
		srv.mu.unlock()
	}()
	back := fs_tenure_linger(mut srv, 't', 'jobs', 'g', 300)
	assert !back, 'a subscriber of group h, or an inactive one of g, ended the linger of g'
}

// while the loop lingers its key is in srv.tenures, so a subscribe starts no
// second loop for the group (fs_tenure_ensure_locked leaves it as it is)
fn test_a_lingering_tenure_is_the_one_a_subscribe_finds() {
	mut srv := tl_server(false)
	key := fs_assign_key('t', 'jobs', 'g')
	t0 := srv.tenures[key] or { panic('no tenure') }
	srv.mu.@lock()
	fs_tenure_ensure_locked(mut srv, 't', 'jobs', 'g')
	srv.mu.unlock()
	t1 := srv.tenures[key] or { panic('no tenure') }
	assert voidptr(t0) == voidptr(t1), 'a subscribe replaced the lingering tenure'
}
