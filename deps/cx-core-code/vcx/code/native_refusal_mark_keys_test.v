module code

// native_refusal_mark_keys_test.v — https://github.com/cx-home/cx-core-code/issues/473
// (slice S5): which refusals the native cache keeps a mark for, and the mark's
// key. The two-process read is vcx/tests/native_refusal_mark_test.v.

fn test_a_refusal_of_the_def_s_own_tree_and_signature_is_kept() {
	for why in ['match_ on o', 'match_ on s: [case] 1 pattern cx.ProgramPattern', 'match_ of 3 arms and 5 kids',
		'if_ ', 'if_', 'for_ over o', 'for_ over zip of i and o', 'iter_ map: a loop exit inside',
		'zip over items of one shape', 'str_ hole o', 'else_ over an err', 'call_b kind-of',
		'call_b arr-put: the shapes'] {
		assert native_rf_keeps(why, false, false), 'kept: ${why}'
	}
}

// design-core473b 14:30 ET 12-17: a reason that reads more than the def's own
// tree and signature keeps no mark — a later program could generate the def
fn test_a_refusal_that_reads_more_than_the_def_and_its_signature_is_not_kept() {
	for why in [
		// the callee: its effects, answer, parameters, compiled form
		'call_d g: callee impure=false effects=false returns=int compiled=true captured=0 fwd=none params=[] specs=0 body=x',
		'call_d f: a labelled call',
		'call_d f: an err argument',
		'call_l: a [?fn] literal outside the compiled subset',
		'call_l: the arguments',
		'call_e x: a name the scope binds',
		'iter_ map: no compiled def',
		// a host or free name: what the scope binds it to
		'a host name x shadowed',
		'free tail',
		// a noted answer, a [par] worker: the process
		'an opaque answer, noted i',
		'call_d f in a [par] worker',
		// the effect rules: a callee's effects
		'a catching form beside an effect call (cx-private#2047)',
		'an effect call beside a call through the evaluator (f) that may leave the run (cx-private#2055)',
		// a switch's refusal (CX_MATCH_NO_FASTPATH)
		'match_ with the #1139 fast path off',
	] {
		assert !native_rf_keeps(why, false, false), 'not kept: ${why}'
	}
	// the self call waiting on its noted answer (native_refusal_waits)
	assert !native_rf_keeps('self call tree: no noted answer', false, false)
	assert !native_rf_keeps('match_ on o', true, false), 'a generation whose self call waited'
	// host-bound keeps its own mark (native_hb_mark)
	assert !native_rf_keeps('host-bound: 3 host call sites, 2 native operations (cx-core-code#371)',
		false, false)
	assert !native_rf_keeps('match_ on o', false, true), 'a host-bound refusal'
	// an answer that is not the noted one / a long signature: no reason named
	assert !native_rf_keeps('', false, false)
}

fn test_the_mark_is_keyed_by_the_attempt_and_apart_from_the_host_bound_mark() {
	sig := [nty(.i64_)]
	plain := native_rf_path(u64(0x473), sig, false, false)
	held := native_rf_path(u64(0x473), sig, true, false)
	theld := native_rf_path(u64(0x473), sig, true, true)
	assert plain != held && held != theld && plain != theld
	assert plain != native_hb_path(u64(0x473), sig, false)
	assert held != native_hb_path(u64(0x473), sig, true)
	assert native_rf_path(u64(0x474), sig, false, false) != plain, 'another def'
	assert native_rf_path(u64(0x473), [nty(.f64_)], false, false) != plain, 'another signature'
	// the build and the switches are folded in: not the bare host-bound key
	assert native_refmark_build != native_seed_salt
}

// a refusal inside an inlined callee keeps no mark: whether the callee is
// inlined depends on its state in the process (connector 75's c--same-origin,
// refused in c--url-part through c--origin-of by a row-61 process, generates
// in a row-75 one, where c--origin-of is a host call)
fn test_a_refusal_inside_an_inlined_callee_is_marked_as_such() {
	mut g := NGen{}
	g.inl << voidptr(&g)
	g.nok()
	assert !g.ok && g.finl, 'a refusal inside an inlined callee'
	mut h := NGen{}
	h.nok()
	assert !h.ok && !h.finl, 'a refusal in the def\'s own body'
	mut k := NGen{}
	k.nok()
	k.inl << voidptr(&k)
	k.nok()
	assert !k.finl, 'the first refusal names where the generation stopped'
}

// nor after a free name was read (what the scope binds it to) or a def was
// called through the evaluator (its answer read in the callee's noted shape);
// a builtin's host site reads neither
fn test_a_refusal_after_a_free_name_or_a_def_call_is_marked_as_such() {
	mut f := NGen{}
	f.frees << NFree{
		name: 'x'
	}
	f.nok()
	assert f.finl, 'a refusal after a free name was read'
	mut d := NGen{}
	d.hosts << NHost{
		name: 'g'
	}
	d.nok()
	assert d.finl, 'a refusal after a call of a def through the evaluator'
	mut b := NGen{}
	b.hosts << NHost{
		bname: 'str-slice'
	}
	b.nok()
	assert !b.finl, 'a builtin host site'
}

// a def with no text hash (an embedded module's) is told apart by its place
// and compiled tree (native_hb_ident): connector 75's c--same-origin read
// c--in-words' 'for_ over o' mark when the key was the signature's alone
fn nrk_def(name string, callee string, line int) CompiledDef {
	return CompiledDef{
		sname:  name
		nparam: 2
		nslots: 3
		spans:  [CSpan{}, CSpan{
			line: line
			col:  3
			file: 1
		}]
		root:   &CN{
			k:    .call_e
			name: callee
			kids: [&CN{
				k:    .local
				slot: 0
			}, &CN{
				k:    .local
				slot: 1
			}]
		}
	}
}

fn test_a_def_with_no_text_hash_keys_its_own_mark() {
	a := nrk_def('c--in-words', 'str-split-whitespace', 10)
	b := nrk_def('c--same-origin', 'c--origin-of', 20)
	assert native_rf_id(a) != 0 && native_rf_id(b) != 0
	assert native_rf_id(a) != native_rf_id(b)
	sig := [nty(.str), nty(.str)]
	assert native_rf_path(native_rf_id(a), sig, false, false) != native_rf_path(native_rf_id(b),
		sig, false, false)
	assert native_rf_id(a) != native_rf_id(nrk_def('c--in-words', 'other', 10)), 'two private defs of one name'
	assert native_rf_id(a) == native_rf_id(nrk_def('c--in-words', 'str-split-whitespace', 10)), 'one body, one key'
	t := CompiledDef{
		sname: 'f'
		shash: 42
	}
	assert native_rf_id(t) == 42, 'a def with text keys by its text hash'
	assert native_rf_id(CompiledDef{}) == 0, 'no place: no mark'
}

// design-core473b 15:37 ET 12-17: a nameless body (a [?fn] literal, a nested
// call's unit) is keyed by its place and tree, not by its signature alone —
// two nameless bodies of one signature at two places keep two marks, and a
// nameless body with no spans keeps none
fn test_a_nameless_body_keys_its_mark_by_its_place() {
	a := nrk_def('', 'f', 10)
	b := nrk_def('', 'f', 11)
	assert native_rf_id(a) != 0 && native_rf_id(b) != 0
	assert native_rf_id(a) != native_rf_id(b), 'two places'
	assert native_rf_id(a) != native_rf_id(nrk_def('', 'g', 10)), 'two trees'
	mut bare := nrk_def('', 'f', 10)
	bare.spans = [CSpan{}]
	assert native_rf_id(bare) == 0, 'no spans: no mark'
}
