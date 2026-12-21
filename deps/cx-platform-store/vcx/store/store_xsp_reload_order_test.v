module store

import sync
import cx
import code { caps_set_all, is_err_value, render_canonical }

// store_xsp_reload_order_test.v — the XSP config-reload verb answers its
// caller before any advert of the generation it applied (§7a.1 F3: the reload
// verb pushes the fresh advert DIRECTLY, after its reply; the ≤250 ms sweep
// re-advertises for reloads applied through the other listeners). The reload
// runs off the server's lock (sx_config_reload_run), and the sweep reads the
// generation under it: a sweep landing between the reload's apply and its
// reply pushed the generation-1 advert AHEAD of the reply, and the caller read
// the advert as its answer (store_remote_umbrella_test.v
// test_store_xsp_config_reload_direct_advert, 'reload: [store-advert
// generation=1 …]' under a parallel make check, three sightings on box-p).
// Deterministic: the reloader itself runs the sweep after it bumps the
// generation, as a sweeper thread scheduled in that window does.

@[heap]
struct RoHold {
mut:
	srv &StoreXspServer = unsafe { nil }
}

fn ro_frames(c &SxConn) []string {
	mut out := []string{}
	mut b := []u8{}
	for sx_out_try_pop(c, mut b) {
		out << b.bytestr()
		b = []u8{}
	}
	return out
}

fn test_a_config_reload_answers_its_caller_before_the_advert_of_its_generation() {
	caps_set_all()
	h := store_open_impl('mem://reload-order', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	mut box := new_svc_config_box(ServiceConfig{}, '', '', '', '')
	mut hold := &RoHold{}
	reloader := fn [mut hold, mut box] () ReloadOutcome {
		box.mu.lock()
		box.gen++
		gen := box.gen
		box.mu.unlock()
		// the sweeper's tick, between the apply and the reply
		mut srv := hold.srv
		srv.mu.lock()
		sx_readvertise_locked(mut srv)
		srv.mu.unlock()
		return ReloadOutcome{
			applied: true
			gen:     gen
			changed: ['timeouts']
		}
	}
	mut srv := &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{
			identity_seed: []u8{len: 32, init: u8(0x21)}
			identity_did:  'did:key:reload-order'
		}
		ctx: ServeContext{
			mounts:   {
				'main': h
			}
			cfgbox:   box
			reloader: reloader
		}
	}
	hold.srv = srv
	srv.next_conn++
	mut c := &SxConn{
		id:          srv.next_conn
		out:         sx_out_queue()
		open:        true
		established: true
		mount:       'main'
	}
	srv.conns[c.id] = c
	srv.mu.lock()
	sx_readvertise_locked(mut srv) // the sweep at generation 0: nothing moved
	srv.mu.unlock()
	assert ro_frames(c).len == 0
	sx_config_reload_run(mut srv, c.id, 200)
	frames := ro_frames(c)
	assert frames.len == 2, 'want the reply and one advert, got ${frames.len}: ${frames}'
	assert frames[0].contains('[config-reload applied=true generation=1'), 'the caller read ${frames[0]#[..120]} before its reply (then ${frames[1]#[..80]})'
	assert frames[1].contains('[store-advert generation=1'), 'the advert after the reply: ${frames[1]#[..120]}'
	_ = cx.mk_int(0)
}
