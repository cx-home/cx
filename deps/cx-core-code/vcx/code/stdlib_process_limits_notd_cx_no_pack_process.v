module code

import cx
import os

// cx-home/cx-core-code#143 (cx-private#1948): a program reads its own resource
// limits and sets its own soft (and, downward, hard) limit, the way a shell's
// `ulimit` does; every child spawned after inherits them (fork/exec keeps the
// limits), so a load harness raises its descriptor limit once before it starts
// a server and a load generator (process.md §3.8).

$if !windows {
	#include <sys/resource.h>
}

struct C.rlimit {
mut:
	rlim_cur u64
	rlim_max u64
}

fn C.getrlimit(resource int, rlp &C.rlimit) int
fn C.setrlimit(resource int, rlp &C.rlimit) int

// the limit names process.md §3.8 reads, in the order `limits` answers them
const proc_limit_names = ['nofile', 'core', 'cpu', 'data', 'fsize', 'stack', 'nproc', 'as']

// proc_limit_name is the §3.8 name of a resource number proc_limit_resource
// answers, or the number itself when none names it
fn proc_limit_name(resource int) string {
	for n in proc_limit_names {
		if r := proc_limit_resource(n) {
			if r == resource {
				return n
			}
		}
	}
	return resource.str()
}

fn proc_limit_resource(name string) ?int {
	$if windows {
		return none
	} $else {
		return match name {
			'nofile' { int(C.RLIMIT_NOFILE) }
			'core' { int(C.RLIMIT_CORE) }
			'cpu' { int(C.RLIMIT_CPU) }
			'data' { int(C.RLIMIT_DATA) }
			'fsize' { int(C.RLIMIT_FSIZE) }
			'stack' { int(C.RLIMIT_STACK) }
			'nproc' { int(C.RLIMIT_NPROC) }
			'as' { int(C.RLIMIT_AS) }
			else { none }
		}
	}
}

fn proc_rlim_node(v u64) cx.Node {
	$if windows {
		return proc_atom('unlimited')
	} $else {
		if v == u64(C.RLIM_INFINITY) {
			return proc_atom('unlimited')
		}
		return proc_int(i64(v))
	}
}

fn proc_limit_pair(res int) ?cx.Node {
	$if windows {
		return none
	} $else {
		mut rl := C.rlimit{}
		if C.getrlimit(res, &rl) != 0 {
			return none
		}
		return cx.mk_map([cx.mk_entry('soft', proc_rlim_node(rl.rlim_cur)),
			cx.mk_entry('hard', proc_rlim_node(rl.rlim_max))])
	}
}

// [$process:limits] — {nofile: {soft: n, hard: n}, core: …, …}; a limit the
// platform does not have is left out; RLIM_INFINITY reads :unlimited.
fn proc_limits() cx.Node {
	$if windows {
		return mk_err('cx-err:CXER4000',
			'E_PROC_SPAWN_FAILED: resource limits are not backed on Windows (process.md §3.8)')
	} $else {
		mut entries := []cx.MapEntry{}
		for name in proc_limit_names {
			res := proc_limit_resource(name) or { continue }
			pair := proc_limit_pair(res) or { continue }
			entries << cx.mk_entry(name, pair)
		}
		return cx.mk_map(entries)
	}
}

// a soft or hard value: a non-negative int, or :unlimited
fn proc_rlim_of(n cx.Node, who string) ?u64 {
	$if windows {
		return none
	} $else {
		if n.is_scalar_node() && n.scalar_kind() == cx.ScalarType.atom_type {
			v := n.scalar_value()
			if v.is_string() && v.string_value() == 'unlimited' {
				return u64(C.RLIM_INFINITY)
			}
			return none
		}
		i := proc_arg_int(n) or { return none }
		if i < 0 {
			return none
		}
		return u64(i)
	}
}

// [$process:set-limit :name soft hard=null] — sets this process's limit and
// answers the {soft, hard} now in force. hard=null keeps the hard limit. A
// soft above the hard, or a hard raised by an unprivileged process, is the
// OS's refusal: CXER4002 naming the limit and the values.
fn proc_set_limit(args []cx.Node) cx.Node {
	$if windows {
		return mk_err('cx-err:CXER4000',
			'E_PROC_SPAWN_FAILED: resource limits are not backed on Windows (process.md §3.8)')
	} $else {
		if args.len < 2 {
			return mk_err('cx-err:CXER0100',
				'E_OPERAND_KIND: set-limit expects a limit name and a soft value')
		}
		name := proc_arg_atom(args[0]) or {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: set-limit expects a limit name atom (${proc_limit_names.map(
				':' + it).join(' ')})')
		}
		res := proc_limit_resource(name) or {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: set-limit: no limit :${name} (one of ${proc_limit_names.map(
				':' + it).join(' ')})')
		}
		mut rl := C.rlimit{}
		if C.getrlimit(res, &rl) != 0 {
			return mk_err('cx-err:CXER4000', 'E_PROC_SPAWN_FAILED: getrlimit(:${name}) failed')
		}
		soft := proc_rlim_of(args[1], 'set-limit') or {
			return mk_err('cx-err:CXER0100',
				'E_OPERAND_KIND: set-limit :${name}: the soft value is a non-negative int or :unlimited')
		}
		mut hard := rl.rlim_max
		if args.len > 2 && !proc_is_null(args[2]) {
			hard = proc_rlim_of(args[2], 'set-limit') or {
				return mk_err('cx-err:CXER0100',
					'E_OPERAND_KIND: set-limit :${name}: the hard value is a non-negative int, :unlimited or null')
			}
		}
		mut want := C.rlimit{
			rlim_cur: soft
			rlim_max: hard
		}
		if C.setrlimit(res, &want) != 0 {
			return mk_err('cx-err:CXER4010',
				'E_PROC_RESOURCE_LIMIT: set-limit :${name} soft=${proc_rlim_text(soft)} hard=${proc_rlim_text(hard)} refused by the OS (the soft value above the hard, or a hard raised without privilege; current soft=${proc_rlim_text(rl.rlim_cur)} hard=${proc_rlim_text(rl.rlim_max)})')
		}
		return proc_limit_pair(res) or { proc_null() }
	}
}

fn proc_rlim_text(v u64) string {
	$if windows {
		return v.str()
	} $else {
		if v == u64(C.RLIM_INFINITY) {
			return 'unlimited'
		}
		return v.str()
	}
}

// cx-home/cx-core-code#143: the `$limits` option of run, spawn and pipeline
// (process.md §3.8) — a map from a limit name to its value for the CHILD only:
// `{nofile: 4096}` sets the soft value and keeps this process's hard one,
// `{nofile: {soft: 4096, hard: 8192}}` sets both, `:unlimited` for none. The
// limits are applied in the child between fork and exec (os.Process.set_rlimit,
// cx-home/v core/rlimit-143), so this process's own limits never move. Each one
// is checked here, before anything is spawned, against what the child may set:
// a soft value above its hard one, or a hard one above this process's hard limit
// without privilege, is refused CXER4010 naming the limit and the values; an
// unknown name or a malformed value is CXER0100. `ok` is false with `e` the err.
fn proc_limits_opt(n cx.Node, verb string) ([]os.ProcessRlimit, cx.Node, bool) {
	mut out := []os.ProcessRlimit{}
	if proc_is_null(n) {
		return out, proc_null(), true
	}
	$if windows {
		return out, mk_err('cx-err:CXER4000',
			'E_PROC_SPAWN_FAILED: ${verb} \$limits: resource limits are not backed on Windows (process.md §3.8)'), false
	} $else {
		if !n.is_map_node() {
			return out, mk_err('cx-err:CXER0100',
				'E_OPERAND_KIND: ${verb} \$limits is a map from a limit name (${proc_limit_names.join(' ')}) to an int, :unlimited or {soft: …, hard: …}'), false
		}
		for e in n.map_entries() {
			name := e.key_str()
			res := proc_limit_resource(name) or {
				return out, mk_err('cx-err:CXER0100',
					'E_OPERAND_KIND: ${verb} \$limits: no limit ${name} (one of ${proc_limit_names.join(' ')})'), false
			}
			mut cur := C.rlimit{}
			if C.getrlimit(res, &cur) != 0 {
				return out, mk_err('cx-err:CXER4000',
					'E_PROC_SPAWN_FAILED: ${verb} \$limits: getrlimit(${name}) failed'), false
			}
			mut soft := u64(0)
			mut hard := cur.rlim_max
			v := if e.is_decl() { proc_null() } else { e.value }
			if v.is_map_node() {
				mut have_soft := false
				for f in v.map_entries() {
					fv := if f.is_decl() { proc_null() } else { f.value }
					match f.key_str() {
						'soft' {
							soft = proc_rlim_of(fv, verb) or {
								return out, mk_err('cx-err:CXER0100',
									'E_OPERAND_KIND: ${verb} \$limits ${name}: soft is a non-negative int or :unlimited'), false
							}
							have_soft = true
						}
						'hard' {
							hard = proc_rlim_of(fv, verb) or {
								return out, mk_err('cx-err:CXER0100',
									'E_OPERAND_KIND: ${verb} \$limits ${name}: hard is a non-negative int or :unlimited'), false
							}
						}
						else {
							return out, mk_err('cx-err:CXER0100',
								'E_OPERAND_KIND: ${verb} \$limits ${name}: unknown key ${f.key_str()} (soft, hard)'), false
						}
					}
				}
				if !have_soft {
					soft = hard
				}
			} else {
				soft = proc_rlim_of(v, verb) or {
					return out, mk_err('cx-err:CXER0100',
						'E_OPERAND_KIND: ${verb} \$limits ${name}: a non-negative int, :unlimited or {soft: …, hard: …}'), false
				}
			}
			inf := u64(C.RLIM_INFINITY)
			soft_over := hard != inf && (soft == inf || soft > hard)
			hard_raised := os.geteuid() != 0 && cur.rlim_max != inf
				&& (hard == inf || hard > cur.rlim_max)
			if soft_over || hard_raised {
				why := if soft_over {
					'the soft value above the hard one'
				} else {
					"a hard value above this process's without privilege"
				}
				return out, mk_err('cx-err:CXER4010',
					'E_PROC_RESOURCE_LIMIT: ${verb} \$limits ${name} soft=${proc_rlim_text(soft)} hard=${proc_rlim_text(hard)} refused (${why}; this process: soft=${proc_rlim_text(cur.rlim_cur)} hard=${proc_rlim_text(cur.rlim_max)})'), false
			}
			out << os.ProcessRlimit{
				resource: res
				soft:     soft
				hard:     hard
			}
		}
		return out, proc_null(), true
	}
}

// proc_limits_merge is a pipeline stage's effective `$limits`: the pipeline's,
// with each limit the stage's own `[opts [limits {…}]]` names replaced by the
// stage's value (per limit name, the way a stage's `cwd` overrides per key).
fn proc_limits_merge(base []os.ProcessRlimit, over []os.ProcessRlimit) []os.ProcessRlimit {
	mut out := []os.ProcessRlimit{cap: base.len + over.len}
	for b in base {
		mut named := false
		for x in over {
			if x.resource == b.resource {
				named = true
				break
			}
		}
		if !named {
			out << b
		}
	}
	out << over
	return out
}
