module code

import os

// scrub_one_zeroing_test.v — https://github.com/cx-home/cx-core-code/issues/385 P3e (design-core385c,
// issuecomment-7547616682). A -prod cx is built with -ftrivial-auto-var-init=zero (V's vgc
// builder, cx-private#1910), which zero-fills every alloca, so the m-byte buffer a kept scrub
// takes was zeroed twice: once by the compiler's auto-var-init and again by the scrub's own
// memset. Half the remaining scrub was redundant (design-core385c's box-2 lldb read, 2,000
// publishes). The buffer is now taken by __builtin_alloca_uninitialized where the compiler has
// it, and the scrub's memset (kept: it is the scrub) is its one zeroing.
//
// The check compiles cx_stack_guard.c as a -prod build does (-O2 -ftrivial-auto-var-init=zero)
// and counts the memset / bzero calls in cx_stack_scrub and cx_stack_scrub_kept: one each. It
// skips (and says so) where cc, objdump or the flag is missing.

const soz_fns = ['cx_stack_scrub', 'cx_stack_scrub_kept']

// soz_zero_calls — [memset / bzero call relocations per function in soz_fns], or [] when the
// toolchain cannot answer.
fn soz_zero_calls() []int {
	src := os.join_path(@VMODROOT, 'code', 'cx_stack_guard.c')
	dir := os.join_path(os.vtmp_dir(), 'scrub_one_zeroing_${os.getpid()}')
	os.mkdir_all(dir) or { return [] }
	defer {
		os.rmdir_all(dir) or {}
	}
	obj := os.join_path(dir, 'g.o')
	c := os.execute('cc -O2 -ftrivial-auto-var-init=zero -c ${os.quoted_path(src)} -o ${os.quoted_path(obj)}')
	if c.exit_code != 0 {
		eprintln('scrub_one_zeroing_test: SKIP — cc -ftrivial-auto-var-init=zero: ${c.output}')
		return []
	}
	d := os.execute('objdump -d -r ${os.quoted_path(obj)}')
	if d.exit_code != 0 {
		eprintln('scrub_one_zeroing_test: SKIP — objdump: ${d.output}')
		return []
	}
	mut counts := []int{len: soz_fns.len}
	mut cur := -1
	for line in d.output.split_into_lines() {
		t := line.trim_space()
		// a function's header: `0000000000000488 <_cx_stack_scrub>:` (Mach-O) or `<cx_stack_scrub>:` (ELF)
		if t.ends_with('>:') && t.contains(' <') {
			name := t.all_after(' <').trim_right('>:').trim_left('_')
			cur = soz_fns.index(name)
			continue
		}
		if cur < 0 {
			continue
		}
		// a call's relocation names its target: ARM64_RELOC_BRANCH26 _bzero / R_X86_64_PLT32 memset-0x4
		if (t.contains('RELOC') || t.contains('R_')) && (t.contains('memset') || t.contains('bzero')) {
			counts[cur]++
		}
	}
	return counts
}

fn test_kept_scrub_zeroes_its_buffer_once() {
	counts := soz_zero_calls()
	if counts.len == 0 {
		return
	}
	for i, f in soz_fns {
		println('scrub_one_zeroing_test: ${f}: ${counts[i]} memset/bzero call(s)')
		assert counts[i] == 1, '${f} zeroes its buffer ${counts[i]} times (auto-var-init + memset); one is the scrub'
	}
}
