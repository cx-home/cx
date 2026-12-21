module main

import code

// stdlib_build_test.v — what a build CONTAINS, as `cx stdlib list` marks it and
// a `[?lib]` refuses it (cx-private#1813 §21, RULED: GAPS-1; mirrors
// cx-home/cx-examples#16). Every bundled module source is embedded in every
// profile, but the natives behind it are compiled in by profile, so the embed
// build listed `cx-stdlib/io`, resolved it, and answered the first call with
// `no callable "io-exists"`. The answer is read off the `-d` gates
// (code.build_composition()); these cases state the embed and cli
// compositions explicitly, so their answers are pinned from the platform build
// this step compiles too. The end-to-end refusal on the embed and cli
// binaries is the profile gate's to grade.

const embed_composition = code.BuildComposition{
	packs_off: ['io', 'env', 'process', 'time', 'random', 'log', 'term', 'http-client', 'sched', 'ffi']
	platform:  false
}

const cli_composition = code.BuildComposition{
	packs_off: []string{}
	platform:  false
}

const platform_composition = code.BuildComposition{
	packs_off: []string{}
	platform:  true
}

fn test_build_composition_names_the_three_profiles() {
	assert embed_composition.profile() == 'embed'
	assert cli_composition.profile() == 'cli'
	assert platform_composition.profile() == 'platform'
	// a cut that is neither: one pack out
	one_out := code.BuildComposition{
		packs_off: ['io']
	}
	assert one_out.profile() == 'custom'
}

fn test_embed_marks_a_packed_out_module_and_names_the_build_that_carries_it() {
	for m in ['io', 'env', 'process', 'random', 'log', 'term', 'http-client', 'sched', 'ffi'] {
		name := 'cx-stdlib/${m}'
		why := embed_composition.module_not_in(name) or {
			assert false, '${name} must be not-in-build at embed (its pack is out)'
			return
		}
		assert why.contains('the embed profile compiles the `${m}` pack out'), why
		assert why.contains('-d cx_no_pack_${m.replace('-', '_')}'), why
		assert why.contains('the cli and platform profiles carry it'), why
		assert embed_composition.module_note(name) == 'not in this build: cli profile'
	}
}

fn test_time_stays_importable_at_embed_and_marks_only_its_clock_reads() {
	// RULED: TIMEP-1 — the `time` pack is the clock reads alone; the module's
	// clock-free half is in every profile, so it is never refused at import.
	assert !is_not_in(embed_composition, 'cx-stdlib/time')
	assert embed_composition.module_note('cx-stdlib/time') == 'clock reads not in this build: cli profile'
	assert cli_composition.module_note('cx-stdlib/time') == ''
}

fn test_a_pure_module_is_contained_in_every_profile() {
	for c in [embed_composition, cli_composition, platform_composition] {
		assert !is_not_in(c, 'cx-stdlib/strings')
		assert c.module_note('cx-stdlib/strings') == ''
		assert c.module_note('cx-stdlib/json') == ''
	}
}

fn test_a_ring2_module_outside_the_platform_build_is_marked_not_refused() {
	// RULED: PNAT-1 — a platform module's pure surface loads and runs on the
	// embed and cli builds (its native-reading cases skip by `packs=platform`),
	// so it is marked in the listing and never refused at import.
	for c in [embed_composition, cli_composition] {
		assert !is_not_in(c, 'cx-platform/store')
		assert c.module_note('cx-platform/store') == 'platform natives not in this build: platform profile'
	}
	assert platform_composition.module_note('cx-platform/store') == ''
}

fn test_the_platform_build_contains_every_bundled_module() {
	for n in code.bundled_stdlib_names() {
		assert !is_not_in(platform_composition, n), n
		assert platform_composition.module_note(n) == '', n
	}
}

// cx-private#1977: a program's table loads a bundled module heads-only and
// runs the static purity check (#1298) on each def when it is first built —
// the load-time check's verdict for a text the load-time check passes. Every
// module of the platform build (core's, the packages', and the V repositories'
// own registrations) passes it at load.
fn test_every_bundled_module_of_the_platform_build_passes_the_load_time_purity_check() {
	names := code.bundled_stdlib_names()
	assert names.len > 0
	for n in names {
		mut t := code.new_seeded_module_table()
		src := t.registered_sources[n] or {
			assert false, '${n} is not registered'
			continue
		}
		mod := code.load_module(src, n, mut t) or {
			assert false, '${n}: ${err}'
			continue
		}
		assert !mod.purity_deferred, n
	}
}

fn test_this_build_reads_its_own_gates() {
	// test-vcx-cmd compiles this step with -d cx_platform (the shipped shape):
	// the running build is the platform profile, contains every module, and
	// its `cx stdlib list` prints two columns throughout.
	c := code.build_composition()
	assert c.profile() == code.build_profile()
	assert c.profile() == compiled_profile()
	assert c.packs_off == excluded_packs()
	for n in code.bundled_stdlib_names() {
		if c.platform && c.packs_off.len == 0 {
			assert code.module_build_note(n) == '', n
		}
		assert code.module_build_note(n) == c.module_note(n), n
	}
}

// is_not_in answers whether the composition refuses `name` at import.
fn is_not_in(c code.BuildComposition, name string) bool {
	if _ := c.module_not_in(name) {
		return true
	}
	return false
}
