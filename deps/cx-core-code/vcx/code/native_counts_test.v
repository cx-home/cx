module code

// native_counts_test.v — cx-core-code#145: a def's run counts, bail counts and
// native state are shared by every [par] worker that calls it, and each count
// is an atomic add (performance_budget.md §6, "Counts across workers"). A
// plain ++ on two workers at once lost one of the two; here eight workers count
// into one def at once and every count must be there, the native demotion must
// be decided by the bail that crossed the line, and the process witnesses
// (native_runs, compiled_def_runs) must count each def's first
// compiled_runs_cap answers exactly and then stand.

const nc_workers = 8
const nc_each = 4000 // nc_workers * nc_each = 32,000, under compiled_runs_cap

fn nc_par(cd &CompiledDef, each int, f fn (&CompiledDef)) {
	mut ts := []thread{}
	for _ in 0 .. nc_workers {
		ts << spawn fn [cd, each, f] () {
			for _ in 0 .. each {
				f(cd)
			}
		}()
	}
	ts.wait()
}

fn nc_bail(cd &CompiledDef) {
	native_count_bail(cd)
}

fn nc_answer(cd &CompiledDef) {
	native_count_answer(cd)
}

fn nc_run(cd &CompiledDef) {
	cd_count(cd, true)
}

fn nc_compiled_bail(cd &CompiledDef) {
	cd_count(cd, false)
}

fn test_native_bails_count_every_worker_and_the_crossing_bail_demotes() {
	mut cd := &CompiledDef{}
	total := u64(nc_workers * nc_each)
	// the demotion line: more than one bail per four compiled runs; with
	// runs at 4 * total the last of the total bails sits exactly on it
	cd.runs = 4 * total
	native_state_set(cd, 2)
	nc_par(cd, nc_each, nc_bail)
	assert cd.native.bails == total, 'every worker bail counted: ${cd.native.bails} of ${total}'
	assert native_state(cd) == 2, 'no bail crossed the line'
	assert native_count_bail(cd) == total + 1
	assert native_state(cd) == 3, 'the bail that crossed the line demotes the def'
}

fn test_native_answers_count_exactly_to_the_cap_then_stand() {
	cd := &CompiledDef{}
	total := u64(nc_workers * nc_each)
	g0 := native_runs()
	nc_par(cd, nc_each, nc_answer)
	assert cd.native.answers == total
	assert native_runs() - g0 == total, 'native_runs counted ${native_runs() - g0} of ${total}'
	// past the cap: the global stands at exactly the cap for this def
	nc_par(cd, 2 * nc_each, nc_answer)
	assert native_runs() - g0 == compiled_runs_cap, 'native_runs counted ${native_runs() - g0} past the cap'
}

fn test_compiled_runs_and_bails_count_every_worker() {
	cd := &CompiledDef{}
	total := u64(nc_workers * nc_each)
	r0 := compiled_def_runs()
	nc_par(cd, nc_each, nc_run)
	nc_par(cd, 100, nc_compiled_bail)
	assert cd.runs == total, 'runs ${cd.runs} of ${total}'
	assert cd.bails == u64(nc_workers * 100), 'bails ${cd.bails}'
	assert compiled_def_runs() - r0 == total
	nc_par(cd, 2 * nc_each, nc_run)
	assert compiled_def_runs() - r0 == compiled_runs_cap, 'compiled_def_runs counted ${compiled_def_runs() - r0} past the cap'
}
