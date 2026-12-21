module store

import time

// cx-private#2060: box-p-p2m2i (2 M pre-copied, 64 writers, 11-19) refused 29 appends
// 'no leaseholder took the journal-append (1 tries in ~30 s; ... reply timeout / connection
// closed mid-exchange)' with no election. The leaseholder's samples at each refusal hold one
// grp_append_wait thread that never returns — parked in propose_opt's 200 us poll sleep from
// the refusal to the end of the run (2 h), past its own 5 s answer bound (grp_append_timeout);
// one such thread more after each refusal. Its client waited for that answer for the
// transport's whole unary budget (xcl_reply_ticks, 30 s): twice the group deadline
// (grp_client_deadline, 15 s), so the one try was the only one, and the retry the protocol
// makes safe (the request id: the group applies an append once) never ran.
//
// A try of a journal-append waits for its answer a little longer than the leaseholder's own
// bound, never the whole deadline: an answer lost on its way (whatever lost it) is a retry,
// not a refusal.

fn test_a_journal_append_try_never_spends_the_whole_deadline() {
	t := jrn_group_try_ticks('journal-append', grp_client_deadline)
	// at least two tries fit in the deadline
	assert i64(t) * i64(time.second) * 2 <= i64(grp_client_deadline), 'one try waits ${t} s of a ${grp_client_deadline} deadline'
	// and a live leaseholder's answer (at most grp_append_timeout) is never cut short
	assert i64(t) * i64(time.second) > i64(grp_append_timeout()), 'a try of ${t} s cuts the leaseholder\'s ${grp_append_timeout()} answer bound'
}

fn test_a_journal_append_try_never_waits_past_the_deadline() {
	assert jrn_group_try_ticks('journal-append', 2500 * time.millisecond) <= 3
	assert jrn_group_try_ticks('journal-append', 200 * time.millisecond) == 1
	assert jrn_group_try_ticks('journal-append', -time.second) == 1
}

fn test_other_group_verbs_keep_the_transport_budget() {
	// a txn verb or a read has no request id to make a retry safe: its budget is unchanged
	assert jrn_group_try_ticks('txn-record', grp_client_deadline) == xcl_reply_ticks
	assert jrn_group_try_ticks('txn-read', grp_client_deadline) == xcl_reply_ticks
}
