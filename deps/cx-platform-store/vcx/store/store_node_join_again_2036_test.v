module store

import time

// cx-private#2036 kind5i: the scale-up's joiner (cxs-3, node 4) logged
// 'join failed: group g: the promotion refused: not-caught-up: learner 4
// holds 0 of 697938' 61 s after it started and never tried again. Its
// [node] was never recorded in the placement (that comes after every
// group's promotion), so the operator read the pod as not caught up for
// good and did nothing more: the scale-down waited 45 min on it. A learner
// still catching up is a refusal for now: the join runs again until it is
// promoted; any other refusal ends it as before.

@[heap]
struct NjCalls {
mut:
	n    int
	errs []string
}

fn nj_join(mut c NjCalls) ! {
	c.n++
	if c.n <= c.errs.len {
		return error(c.errs[c.n - 1])
	}
}

fn test_a_join_refused_while_its_learner_catches_up_runs_again() {
	mut c := &NjCalls{
		errs: [
			"group g: the promotion refused: [err code=cx-err:CXER5061 message='E_XSP_STORE_GROUP: not-caught-up: learner 4 holds 0 of 697938']",
			"group g: the promotion refused: [err code=cx-err:CXER5061 message='E_XSP_STORE_GROUP: not-caught-up: learner 4 holds 690112 of 697990']",
		]
	}
	store_node_join_until(fn [mut c] () ! {
		nj_join(mut c)!
	}, time.millisecond, 0) or { assert false, 'the join ended refused: ${err.msg()}' }
	assert c.n == 3, 'the join ran ${c.n} time(s); a learner catching up is refused for now, then promoted'
}

fn test_any_other_refusal_ends_the_join() {
	mut c := &NjCalls{
		errs: ['group g: the learner add refused: [err code=cx-err:CXER5061 message=\'E_XSP_STORE_GROUP: join token expired\']']
	}
	mut why := ''
	store_node_join_until(fn [mut c] () ! {
		nj_join(mut c)!
	}, time.millisecond, 0) or { why = err.msg() }
	assert c.n == 1
	assert why.contains('join token expired')
}

fn test_a_bounded_join_ends_after_its_tries() {
	mut c := &NjCalls{
		errs: ['not-caught-up: learner 4 holds 0 of 9', 'not-caught-up: learner 4 holds 0 of 9',
			'not-caught-up: learner 4 holds 0 of 9', 'not-caught-up: learner 4 holds 0 of 9']
	}
	mut why := ''
	store_node_join_until(fn [mut c] () ! {
		nj_join(mut c)!
	}, time.millisecond, 3) or { why = err.msg() }
	assert c.n == 3
	assert why.contains('not-caught-up')
}

// cx-private#2036 box-1 ks 1127T2327 scale-up (store 29d7e526): the joiner
// cxs-3 (node 4) was refused once 'not-caught-up' and ran again; its next run
// sent the promotion while the group still held a configuration change (the
// leaseholder changed at 01:44:41 ET+5, term 8), grp_change_until waited its
// 60 s on 'a membership change is in progress', and the join ended 'join
// failed: group g: the promotion refused: … a membership change is in
// progress'. Node 4 stayed a learner with no [node] in the placement, and the
// operator logged 'not caught up: cxs-3 (no placement node for did:key:…)'
// for the 1,800 s wait and the 6,600 s cap. A change in progress is a refusal
// for now, as a learner catching up is: the join runs again.
fn test_a_join_refused_while_a_membership_change_is_in_progress_runs_again() {
	mut c := &NjCalls{
		errs: [
			"group g: the promotion refused: [err code=cx-err:CXER5061 message='E_XSP_STORE_GROUP: not-caught-up: learner 4 holds 0 of 948548']",
			"group g: the promotion refused: [err code=cx-err:CXER5061 message='E_XSP_STORE_GROUP: a membership change is in progress']",
			"group g: the learner add refused: [err code=cx-err:CXER5061 message='E_XSP_STORE_GROUP: a membership change is in progress']",
		]
	}
	store_node_join_until(fn [mut c] () ! {
		nj_join(mut c)!
	}, time.millisecond, 0) or { assert false, 'the join ended refused: ${err.msg()}' }
	assert c.n == 4, 'the join ran ${c.n} time(s); a change in progress is refused for now, then the join goes through'
}

fn test_a_bounded_join_ends_after_its_tries_while_a_change_stays_in_progress() {
	mut c := &NjCalls{
		errs: ['a membership change is in progress', 'a membership change is in progress',
			'a membership change is in progress', 'a membership change is in progress']
	}
	mut why := ''
	store_node_join_until(fn [mut c] () ! {
		nj_join(mut c)!
	}, time.millisecond, 2) or { why = err.msg() }
	assert c.n == 2
	assert why.contains('in progress')
}
