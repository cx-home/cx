@[has_globals]
module code

import sync.stdatomic

// eval_owner.v — which top-level evaluation the calling thread runs (cx-core-code#303).
//
// An io handle a program opens and never closes used to stay open after eval_code answered:
// nothing could reach it (the answer is a string), but it sat in g_io_reg with is_open true, so a
// process that runs many evaluations — the C ABI, a flow host, a test process — held one
// descriptor per evaluation for its whole life (cx-core-code#301: ~250 evaluations met EMFILE
// at box-p's soft limit of 256). The CLI never saw it: its one evaluation ends with the process.
//
// Closing "every handle registered since the evaluation began" at its end would close handles
// another thread's evaluation opened meanwhile (evaluations run in parallel in one process:
// parallel_eval_bench, the C ABI). So a handle has an owner: the top-level evaluation whose
// thread opened it. eval_code and the streaming entry draw an owner when the calling thread
// runs none (a nested entry keeps the outer one), every thread an evaluation spawns adopts it
// with the spawner's CapCarry ([par] workers, tasks, futures, the scheduler), io_register stamps
// it on the handle, and the entry that drew the owner closes what that owner still holds as it
// answers (io_close_owned). A plain u64 in thread-local storage holds no pointer, so it needs no
// collector root; 0 means no evaluation, and a handle opened off any evaluation is never closed
// for one.
@[thread_local]
__global (
	g_tl_eval_owner u64
)

__global (
	g_eval_owner_next u64
)

// eval_owner_cur answers the calling thread's evaluation owner, 0 off any evaluation.
pub fn eval_owner_cur() u64 {
	return g_tl_eval_owner
}

// eval_owner_begin draws a fresh owner for a top-level evaluation and installs it on the calling
// thread; inside an evaluation (a nested entry) it answers 0 and the outer owner stands.
fn eval_owner_begin() u64 {
	if g_tl_eval_owner != 0 {
		return 0
	}
	o := stdatomic.add_u64(&g_eval_owner_next, 1) + 1
	g_tl_eval_owner = o
	return o
}

// eval_owner_end closes the io handles owner `o` still holds and leaves the thread off any
// evaluation; a 0 (the nested entry's) does nothing.
fn eval_owner_end(o u64) {
	if o == 0 {
		return
	}
	io_close_owned(o)
	g_tl_eval_owner = 0
}

// eval_owner_adopt installs a spawner's owner on a spawned thread (caps_thread_adopt).
fn eval_owner_adopt(o u64) {
	g_tl_eval_owner = o
}
