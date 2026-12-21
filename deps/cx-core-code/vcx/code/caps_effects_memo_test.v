module code

import os

// caps_effects_memo_test.v — https://github.com/cx-home/cx-core-code/issues/465
// (a call of a def with [effects] rebuilt the capability set every time: 13
// allocations, about 1.3 KB a call, 3 % of an audit:emit loop). The narrowed
// set depends only on the caller's set, the def's declared list and its
// defining scope, so a second and later call under the same caller's set uses
// the set made the first time — and what a body may do is unchanged: a caller
// whose set differs, a set changed in place between two calls, a revoked
// thread and a different declared list each get their own narrowing.

struct CemOwner {
	n int
}

fn cem_owner() voidptr {
	return voidptr(&CemOwner{
		n: 1
	})
}

fn cem_push_bytes(allowed []string, owner voidptr, n int) i64 {
	// warm: the first call under a caller's set builds and keeps the set
	s0 := caps_push_effects_narrowed(allowed, owner)
	caps_restore(s0)
	a0 := gc_thread_allocated()
	for _ in 0 .. n {
		s := caps_push_effects_narrowed(allowed, owner)
		caps_restore(s)
	}
	return i64(gc_thread_allocated() - a0)
}

// bar 1: a second and later call of the same def under the same caller's set
// allocates 0 B in caps_push_effects_narrowed — under the process grant, and
// under a caller that is itself a command body's narrowing
fn test_a_repeat_effects_narrowing_allocates_nothing() {
	caps_set_all()
	effects_trace_disable()
	owner := cem_owner()
	allowed := ['clock', 'read']
	b := cem_push_bytes(allowed, owner, 1000)
	println('465 read: 1,000 narrowings under the process grant: ${b} B')
	assert b == 0, '1,000 narrowings under the process grant allocated ${b} B (${b / 1000} B a call)'
	outer := caps_push_effects_narrowed(['clock', 'read', 'write'], cem_owner())
	bn := cem_push_bytes(allowed, owner, 1000)
	caps_restore(outer)
	println('465 read: 1,000 narrowings under a narrowed caller: ${bn} B')
	assert bn == 0, '1,000 narrowings under a narrowed caller allocated ${bn} B (${bn / 1000} B a call)'
	caps_set_empty()
}

// the program form: a def with [effects] called 200 times on the walker
// builds its narrowed set once
fn test_a_def_with_effects_called_in_a_loop_builds_its_set_once() {
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/time' as=time]
[?def tick impure [effects [clock]] (\$i) [+ \$i [?if [> [\$time:monotonic-now] 0] [then 0] [else 1]]]]
[\$sum [?for [in \$i [\$range 1 200]] [yield [\$tick \$i]]]]"
	b0 := g_caps_narrow_builds
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	assert got.trim_space() == '20100', got
	built := g_caps_narrow_builds - b0
	println('465 read: 200 calls of a def with [effects] built ${built} narrowed sets')
	assert built <= 2, '200 calls of one def with [effects] built ${built} narrowed sets'
	caps_set_empty()
}

// bar 2: a def called under two different caller sets in turn — the second
// caller's refusal stands every time, the first caller's grant too
fn test_a_call_under_a_caller_whose_set_differs_is_still_refused() {
	effects_trace_disable()
	owner := cem_owner()
	allowed := ['read', 'clock']
	caps_set_all()
	wide := caps_cur()
	caps_set_list(['clock']) or { panic(err) }
	narrow := caps_cur()
	for round in 0 .. 3 {
		g_active_caps = wide
		s1 := caps_push_effects_narrowed(allowed, owner)
		assert cap_allowed('read'), 'round ${round}: the wide caller lost read'
		assert cap_guard('write', 'probe') != none, 'round ${round}: write is outside [effects]'
		caps_restore(s1)
		g_active_caps = narrow
		s2 := caps_push_effects_narrowed(allowed, owner)
		assert cap_guard('read', 'probe') != none, 'round ${round}: a caller without read was granted read'
		assert cap_allowed('clock')
		caps_restore(s2)
	}
	caps_set_empty()
}

// bar 2: the caller's set changed in place between two calls (a net scope
// and a read root recorded on the set already installed) — the second call
// reads the new scope, not the one the first call was narrowed from
fn test_a_set_changed_between_two_calls_is_read_again() {
	effects_trace_disable()
	owner := cem_owner()
	caps_set_list(['net', 'read']) or { panic(err) }
	caps_set_net_hosts(['a.example:1'])
	s1 := caps_push_effects_narrowed(['net'], owner)
	assert cap_net_specs() == ['a.example:1']
	caps_restore(s1)
	caps_set_net_hosts(['b.example:2'])
	s2 := caps_push_effects_narrowed(['net'], owner)
	assert cap_net_specs() == ['b.example:2'], 'a narrowing kept the scope the caller had before its set changed'
	caps_restore(s2)

	base := os.join_path(os.temp_dir(), 'cem465_${os.getpid()}')
	da := os.join_path(base, 'a')
	db := os.join_path(base, 'b')
	os.mkdir_all(da) or { panic(err) }
	os.mkdir_all(db) or { panic(err) }
	defer {
		os.rmdir_all(base) or {}
	}
	caps_set_read_roots([da])
	s3 := caps_push_effects_narrowed(['read'], owner)
	assert caps_path_allowed('read', os.join_path(da, 'f'))
	assert !caps_path_allowed('read', os.join_path(db, 'f'))
	caps_restore(s3)
	caps_set_read_roots([db])
	s4 := caps_push_effects_narrowed(['read'], owner)
	assert caps_path_allowed('read', os.join_path(db, 'f')), 'the new read root was not read'
	assert !caps_path_allowed('read', os.join_path(da, 'f')), 'the old read root still admits a read'
	caps_restore(s4)
	caps_set_empty()
}

// a set narrowed while the thread is revoked is not used once it is not
fn test_a_narrowing_made_while_revoked_is_not_kept() {
	effects_trace_disable()
	owner := cem_owner()
	caps_set_all()
	tid := cap_thread_id()
	caps_revoke_thread(tid)
	s1 := caps_push_effects_narrowed(['read'], owner)
	assert !cap_allowed('read')
	caps_restore(s1)
	caps_unrevoke_thread(tid)
	s2 := caps_push_effects_narrowed(['read'], owner)
	assert cap_allowed('read'), 'a narrowing made while revoked denied read after the revoke was lifted'
	caps_restore(s2)
	caps_set_empty()
}

// a different declared list, and a different defining scope, under the same
// caller's set: each its own set (the runner-grant walk reads narrowed_by)
fn test_a_different_declared_list_or_owner_gets_its_own_set() {
	effects_trace_disable()
	oa := cem_owner()
	ob := cem_owner()
	caps_set_all()
	for _ in 0 .. 3 {
		s1 := caps_push_effects_narrowed(['read'], oa)
		assert cap_allowed('read') && !cap_allowed('write')
		assert unsafe { &CapSet(caps_cur()) }.narrowed_by == oa
		caps_restore(s1)
		s2 := caps_push_effects_narrowed(['write'], oa)
		assert cap_allowed('write') && !cap_allowed('read')
		caps_restore(s2)
		s3 := caps_push_effects_narrowed(['read'], ob)
		assert unsafe { &CapSet(caps_cur()) }.narrowed_by == ob, 'a set narrowed for one defining scope answered for another'
		assert unsafe { &CapSet(caps_cur()) }.narrowed_from == g_active_caps
		caps_restore(s3)
	}
	// the runner's caller-grant lift still walks to the caller's grant
	s4 := caps_push_effects_narrowed(['read'], oa)
	s5 := caps_push_effects_narrowed(['read'], oa)
	g := caps_push_runner_caller_grant()
	assert caps_cur() == g_active_caps
	caps_pop_grant(g)
	caps_restore(s5)
	caps_restore(s4)
	caps_set_empty()
}

// many threads narrowing under one shared caller's set at once ([?par]
// workers adopt their spawner's set): each reads its own declared list
fn test_threads_narrowing_under_one_set_read_their_own_lists() {
	effects_trace_disable()
	caps_set_all()
	owner := cem_owner()
	mut ths := []thread bool{}
	for i in 0 .. 8 {
		ths << spawn fn (c CapCarry, i int, owner voidptr) bool {
			caps_thread_adopt(c)
			defer {
				caps_thread_unadopt()
			}
			lists := [['read'], ['write'], ['net'], ['clock'], ['env'], ['read', 'write']]
			for k in 0 .. 2000 {
				l := lists[(i + k) % lists.len]
				s := caps_push_effects_narrowed(l, owner)
				for name in capability_names() {
					if cap_allowed(name) != (name in l) {
						caps_restore(s)
						return false
					}
				}
				caps_restore(s)
			}
			return true
		}(cap_thread_carry(), i, owner)
	}
	for t in ths {
		assert t.wait(), 'a thread read another declared list'
	}
	caps_set_empty()
}

// ── what the kept narrowings keep (the keeper's hold, issuecomment-7787867266) ──
//
// A kept narrowing is itself a caller's set for the calls its body makes, so
// a memo per set follows the call path. The bound: a self-recursive command
// installs the set it already runs under (one kept set at any depth), and no
// set deeper than caps_memo_depth_max keeps a memo, so one root set keeps at
// most 4 + 16 + 64 = 84 narrowings whatever the call graph.

// cem_kept counts the narrowings kept under `root`, through every memo slot.
fn cem_kept(root voidptr) int {
	if root == unsafe { nil } {
		return 0
	}
	p := unsafe { &CapSet(root) }
	mut n := 0
	for i in 0 .. 4 {
		mp := p.memo[i]
		if mp == unsafe { nil } {
			continue
		}
		m := unsafe { &CapMemo(mp) }
		n += 1 + cem_kept(m.set)
	}
	return n
}

// cem_recurse narrows as a self-recursive [effects] def does: each level
// under the set the level above installed, restored on the way back
fn cem_recurse(depth int, allowed []string, owner voidptr) {
	if depth == 0 {
		return
	}
	s := caps_push_effects_narrowed(allowed, owner)
	cem_recurse(depth - 1, allowed, owner)
	caps_restore(s)
}

fn test_a_self_recursive_effects_call_keeps_one_set() {
	effects_trace_disable()
	caps_set_all()
	root := g_active_caps
	owner := cem_owner()
	cem_recurse(10000, ['read', 'clock'], owner)
	cem_recurse(10000, ['read', 'clock'], owner)
	kept := cem_kept(root)
	println('465 read: a self-recursive [effects] call to depth 10,000, twice: ${kept} kept sets')
	assert kept <= 1, 'a recursion to depth 10,000 kept ${kept} narrowed sets'
	// it still runs under its own narrowing at every depth
	s1 := caps_push_effects_narrowed(['read'], owner)
	s2 := caps_push_effects_narrowed(['read'], owner)
	assert cap_allowed('read') && !cap_allowed('write')
	g := caps_push_runner_caller_grant()
	assert caps_cur() == root, 'the runner lift no longer reaches the caller of a recursion'
	caps_pop_grant(g)
	caps_restore(s2)
	caps_restore(s1)
	caps_set_empty()
}

// two commands of two scopes calling each other down a tree by the data: the
// left child through one, the right through the other (2^16 distinct paths)
fn cem_tree(depth int, oa voidptr, ob voidptr) {
	if depth == 0 {
		return
	}
	sa := caps_push_effects_narrowed(['read', 'clock'], oa)
	cem_tree(depth - 1, oa, ob)
	caps_restore(sa)
	sb := caps_push_effects_narrowed(['read', 'write'], ob)
	cem_tree(depth - 1, oa, ob)
	caps_restore(sb)
}

fn test_two_commands_calling_each_other_keep_a_bounded_count() {
	effects_trace_disable()
	caps_set_all()
	root := g_active_caps
	cem_tree(16, cem_owner(), cem_owner())
	kept := cem_kept(root)
	println('465 read: two [effects] defs calling each other down a depth-16 tree: ${kept} kept sets')
	assert kept <= 84, 'a depth-16 call tree kept ${kept} narrowed sets (bound 84)'
	caps_set_empty()
}

// a def made per iteration (a new defining scope each time): the caller's set
// keeps the narrowings of the last four scopes only, and so at most those four
// scopes (each with the bindings it closes over) past their call
fn test_a_def_made_per_iteration_keeps_four_scopes() {
	effects_trace_disable()
	caps_set_all()
	root := g_active_caps
	mut owners := []voidptr{}
	for _ in 0 .. 100 {
		o := cem_owner()
		owners << o
		s := caps_push_effects_narrowed(['read'], o)
		caps_restore(s)
	}
	kept := cem_kept(root)
	p := unsafe { &CapSet(root) }
	mut held := []voidptr{}
	for i in 0 .. 4 {
		if p.memo[i] != unsafe { nil } {
			held << unsafe { &CapMemo(p.memo[i]) }.owner
		}
	}
	println('465 read: 100 defs made per iteration: ${kept} kept sets, ${held.len} scopes held')
	assert kept <= 4 && held.len <= 4
	for h in held {
		assert h in owners[96..], 'a scope older than the last four is still held'
	}
	caps_set_empty()
}
