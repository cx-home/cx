module store

import time
import code { mk_err }
import cx

// cx-private#2060: 14 appends of the 10 M row (box-p-p2m2f) were refused 'no
// leaseholder took the journal-append' and nothing more, so a lease that
// lapsed could not be told from an answer that never came. The refusal now
// names what each try got.

fn test_a_group_refusal_names_what_its_tries_got() {
	mut t := JrnGroupTries{
		start: time.now()
	}
	t.note('127.0.0.1:1', 2 * time.millisecond, true, mk_err(sx_err_not_leaseholder,
		'E_XSP_STORE_NOT_LEASEHOLDER: this voter of group `g1` is not its leaseholder; leader=xsp://127.0.0.1:2 leader-did=did:key:z'))
	t.note('127.0.0.1:2', 9 * time.second, false, xcl_unreachable('journal-append', 'reply timeout'))
	t.note('127.0.0.1:4', time.millisecond, true, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: no replication group `g1` on this daemon'))
	t.note('127.0.0.1:2', time.millisecond, true, cx.mk_string('[entry seq=1]'))
	txt := t.text()
	assert txt.starts_with('4 tries in '), txt
	assert txt.contains('1 not-leaseholder (the last naming xsp://127.0.0.1:2)'), txt
	assert txt.contains('1 unreachable (the last: xsp journal-append: reply timeout)'), txt
	assert txt.contains('1 outside the group'), txt
	assert txt.contains('the longest 9000 ms at 127.0.0.1:2'), txt
	assert !txt.contains('other'), txt
}

fn test_a_refusal_with_no_try_says_so() {
	t := JrnGroupTries{
		start: time.now()
	}
	assert t.text().starts_with('0 tries in '), t.text()
	assert !t.text().contains('longest'), t.text()
}
