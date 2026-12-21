module code

import cx
import time as vtime

// stdlib_time_clock_notd_cx_no_pack_time.v — the `time` PACK (spec §4
// embed profile, `-d cx_no_pack_time`): the six wall-clock reads of
// cx-stdlib/time and nothing else (RULED: TIMEP-1, #1586). Every other time
// primitive is clock-free and lives in stdlib_time.v, which carries no pack
// gate, so an embed build keeps parsing, formatting, construction, duration
// and calendar arithmetic, the recurrence and business-calendar surfaces, and
// loses only what reads the host clock — the reads the `clock` capability
// already names (time.md §8; `time_clock_prims`, effect_alignment.v).

// time_clock_stdlib_builtin answers the six clock reads, each behind the
// `clock` capability, and none for every other name.
fn time_clock_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if name !in time_clock_prims {
		return none
	}
	if d := cap_guard('clock', name) {
		return d
	}
	match name {
		'time-now' {
			n := vtime.utc()
			return time_datetime_node(dt_from_instant(n.unix_nano(), 0).datetime_string())
		}
		'time-today' {
			n := vtime.utc()
			return time_date_node(dt_from_instant(n.unix_nano(), 0).date_string())
		}
		'time-instant-now' {
			n := vtime.utc()
			return time_int(n.unix_nano())
		}
		'time-monotonic-now' {
			// cx-home/v#107 L3: CX_GC_EPOCH_LOAD=2's clock-site epoch, before the read
			gc_epoch_load_once()
			return time_int(i64(vtime.sys_mono_now()))
		}
		'time-utc-now' {
			n := vtime.utc()
			return time_datetime_node(dt_from_instant(n.unix_nano(), 0).datetime_string())
		}
		'time-system-timezone' {
			return time_str('UTC')
		}
		else {
			return none
		}
	}
}

// time_stdlib_builtin is the WHOLE module's primitive dispatch at a build
// that carries the pack — the clock reads, then the clock-free half. It is
// the entry point for V callers outside the evaluator's chain (sched's timer
// arithmetic, the xap host's clock and cron reads), which are themselves
// compiled only where the pack is.
pub fn time_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if e := time_arity_refusal(name, args) {
		return e
	}
	if r := time_clock_stdlib_builtin(name, args) {
		return r
	}
	return time_pure_stdlib_builtin(name, args)
}
