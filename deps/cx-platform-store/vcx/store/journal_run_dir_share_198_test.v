module store

import sync
import sync.stdatomic

// cx-platform-store#198 (P1X): tests/store_core_umbrella_test.v's
// test_concurrent_two_handle_publishers_keep_one_chain reopened 25 of its 50
// published entries when four test runs shared box-p. Traced on box-2 (12-13): the
// program reads [n 25] 18 times in 160 at 8 runs a time, and 0 in 160 when the root
// is opened once before the two workers. Every red holds exactly 25, one entry a
// seq, actors mixed: the two handles over the one shared store (#628) each built a
// run directory of their own. jrn_run_dir looks for a sibling id's directory with
// the registry's lock let go, then loads and installs its own; two first touches
// that both look before either installs keep two directories, each handle's laned
// appends advance only its own, and the chain forks (one seq written twice, the
// later alias kept). A second id over the same live store must get the directory
// the first one holds, whatever the order the two first touches meet in.

const rds198_rounds = 400

struct Rds198Arg {
	id int
mut:
	gate &u64
	out  &voidptr
	done &u64
}

fn rds198_touch(a Rds198Arg) {
	for stdatomic.load_u64(a.gate) == 0 {
	}
	d := jrn_run_dir(a.id, true)
	unsafe {
		*a.out = voidptr(d)
	}
	stdatomic.add_u64(a.done, 1)
}

fn rds198_store() &MemStore {
	return &MemStore{
		backend: 'mem'
		is_open: true
		op_lock: sync.new_mutex()
	}
}

// control: two ids over one store touched one after the other share one directory
// (the P10 sharing path this test leans on)
fn test_two_ids_over_one_store_share_a_run_dir_in_turn_198() {
	ms := rds198_store()
	a := store_register(ms)
	b := store_register(ms)
	da := jrn_run_dir(a, true)
	db := jrn_run_dir(b, true)
	assert voidptr(da) == voidptr(db), 'control: a second id over the same live store built its own run directory with no race'
}

fn test_two_first_touches_at_once_share_one_run_dir_198() {
	mut forks := 0
	for _ in 0 .. rds198_rounds {
		ms := rds198_store()
		a := store_register(ms)
		b := store_register(ms)
		mut gate := u64(0)
		mut done := u64(0)
		mut pa := unsafe { nil }
		mut pb := unsafe { nil }
		t1 := spawn rds198_touch(Rds198Arg{ id: a, gate: &gate, out: &pa, done: &done })
		t2 := spawn rds198_touch(Rds198Arg{ id: b, gate: &gate, out: &pb, done: &done })
		stdatomic.store_u64(&gate, 1)
		t1.wait()
		t2.wait()
		assert stdatomic.load_u64(&done) == 2
		if pa != pb {
			forks++
		}
	}
	assert forks == 0, '${forks} of ${rds198_rounds} rounds: two ids over one live store touched at once kept two run directories (the chain forks: #198)'
}
