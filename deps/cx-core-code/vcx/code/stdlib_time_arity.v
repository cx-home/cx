@[has_globals]
module code

import cx

// time_builtin_arity — the arguments each time- builtin's native arm reads
// (cx-core-code#180): what stdlib/time.cx's forwarding def passes it, the
// optional $opts with its default included. The arms index args[i] before any
// count, so a direct call of the Ring-0 spelling with fewer (`[$time-parse-cron
// "0 6 * * *" "UTC"]`) killed the process with a V panic instead of answering
// an [err] (code.md §9.2, §9.3 — the cx-core-code#25 shape for effect points).
// test_time_builtin_arity_matches_the_module holds this table to stdlib/time.cx;
// a name absent here reads no argument.
__global g_time_builtin_arity voidptr

// time_builtin_arity is built on first use and published once (cx-core-code#63): a const map is
// built before main by every program, a built executable's start-up included (cx-private#2068).
fn time_builtin_arity() map[string]int {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_time_builtin_arity) })
	if p != unsafe { nil } {
		return unsafe { *(&map[string]int(voidptr(p))) }
	}
	m := &map[string]int{}
	unsafe {
		*m = time_builtin_arity_build()
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_time_builtin_arity) }, voidptr(m))
	return *m
}

fn time_builtin_arity_build() map[string]int {
	return {
		'time-add':                2
		'time-add-days':           2
		'time-add-hours':          2
		'time-add-minutes':        2
		'time-add-months':         2
		'time-add-months-strict':  2
		'time-add-open-duration':  3
		'time-add-seconds':        2
		'time-add-years':          2
		'time-date':               3
		'time-datetime':           6
		'time-datetime-with-tz':   7
		'time-day':                1
		'time-day-of-year':        1
		'time-days-in-month':      2
		'time-diff':               2
		'time-duration-add':       2
		'time-duration-d':         1
		'time-duration-div':       2
		'time-duration-h':         1
		'time-duration-m':         1
		'time-duration-ms':        1
		'time-duration-mul':       2
		'time-duration-parts':     1
		'time-duration-s':         1
		'time-duration-sub':       2
		'time-duration-total-h':   1
		'time-duration-total-ms':  1
		'time-duration-total-s':   1
		'time-format-cron':        1
		'time-format-duration':    1
		'time-format-iso8601':     1
		'time-format-relative':    2
		'time-format-rfc2822':     1
		'time-format-rfc3339':     1
		'time-format-rrule':       1
		'time-format-with-format': 2
		'time-from-unix':          1
		'time-from-unix-ms':       1
		'time-from-unix-ns':       1
		'time-hour':               1
		'time-instant-now-mock':   1
		'time-is-after':           2
		'time-is-before':          2
		'time-is-leap-year':       1
		'time-is-same':            2
		'time-is-same-day':        2
		'time-is-valid-rule':      1
		'time-minute':             1
		'time-mock-advance':       1
		'time-mock-set':           1
		'time-month':              1
		'time-nanosecond':         1
		'time-next-occurrence':    2
		'time-next-open-instant':  2
		'time-now-mock':           1
		'time-nth-occurrence':     2
		'time-occurrences-in':     3
		'time-parse-cron':         3
		'time-parse-date':         1
		'time-parse-datetime':     1
		'time-parse-duration':     1
		'time-parse-instant':      1
		'time-parse-rfc2822':      1
		'time-parse-rfc3339':      1
		'time-parse-rrule':        4
		'time-parse-strftime':     2
		'time-parse-time':         1
		'time-parse-with-format':  2
		'time-recurrence':         4
		'time-rule-bound':         1
		'time-rule-freq':          1
		'time-rule-is-finite':     1
		'time-second':             1
		'time-subtract':           2
		'time-time':               3
		'time-time-of':            1
		'time-timezone':           1
		'time-timezone-offset':    1
		'time-to-timezone':        2
		'time-to-unix':            1
		'time-to-unix-ms':         1
		'time-to-unix-ns':         1
		'time-to-utc':             1
		'time-today-mock':         1
		'time-validate-rule':      1
		'time-week-of-year':       1
		'time-weekday':            1
		'time-year':               1
	}
}

// time_arity_refusal answers CXER0100 naming the builtin and its arity when a
// time- call carries fewer arguments than its arm reads.
fn time_arity_refusal(name string, args []cx.Node) ?cx.Node {
	// read in place (cx-core-code#471): `m[name] or { … }` copied the map and
	// built an error value on every miss — every clock read is a miss (the
	// six take no argument), ~20 % of a [$time-monotonic-now] call
	mut m := time_builtin_arity()
	wp := unsafe { &int(m.value_ptr(name)) }
	if isnil(wp) {
		return none
	}
	want := unsafe { *wp }
	if args.len >= want {
		return none
	}
	return mk_err('cx-err:CXER0100',
		'\$${name}: expected ${want} argument(s), got ${args.len} (stdlib/time.cx forwards them all; code.md §9.3)')
}
