module main

import os

// cc_kit_dylib_dirs_test.v — the CLI link kit (tools/cc_kit.sh, cx-private#1934
// s2b) keeps what a dynamic library's -l needs to link: the -L directory it was
// found in. cc_kit.sh copies a -lX into the kit when a libX.a sits in a -L
// directory and drops every -L; a library that is only dynamic (libpq,
// libmysqlclient, libssl in a columnar kit: cx-platform-reference#15) stayed
// a bare -lX in link.args, and `cx build --native` with that kit failed at
// OUT's link: `ld: library 'pq' not found`. Here a kit is recorded from a link
// of a one-file program against a dynamic-only libcxkitdy in its own
// directory, and the program is linked again from the kit alone
// (libcx-cli.a + @link.args), as build_link_image does.

fn test_a_kit_keeps_the_directory_of_a_dynamic_only_library() {
	cc := os.find_abs_path_of_executable('cc') or { return }
	tool := os.join_path(os.dir(@FILE), '..', 'tools', 'cc_kit.sh')
	assert os.exists(tool), tool
	dir := os.join_path(os.temp_dir(), 'cx_cckit_${os.getpid()}')
	os.mkdir_all(os.join_path(dir, 'dy')) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'kit')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	ext := $if macos { 'dylib' } $else { 'so' }
	shflag := $if macos { '-dynamiclib' } $else { '-shared -fPIC' }
	os.write_file(os.join_path(dir, 'dy', 'dy.c'), 'int cxkitdy_answer(void) { return 42; }\n') or {
		panic(err)
	}
	lib := os.join_path(dir, 'dy', 'libcxkitdy.${ext}')
	r0 := os.execute('${cc} ${shflag} -o ${os.quoted_path(lib)} ${os.quoted_path(os.join_path(dir,
		'dy', 'dy.c'))}')
	assert r0.exit_code == 0, r0.output
	prog := os.join_path(dir, 'main.c')
	os.write_file(prog,
		'int cxkitdy_answer(void);\nint main(void) { return cxkitdy_answer() == 42 ? 0 : 1; }\n') or {
		panic(err)
	}
	kit := os.join_path(dir, 'kit')
	// the recorded link: V's final cc call shape (a C flag, -o, the source, -L, -l)
	r1 := os.execute('CX_KIT_DIR=${os.quoted_path(kit)} sh ${os.quoted_path(tool)} -O1 -o ${os.quoted_path(os.join_path(dir,
		'first'))} ${os.quoted_path(prog)} -L${os.quoted_path(os.join_path(dir, 'dy'))} -lcxkitdy')
	assert r1.exit_code == 0, r1.output
	largs := os.read_file(os.join_path(kit, 'link.args')) or { panic(err) }
	assert largs.contains('-lcxkitdy'), largs
	// linked again from the kit alone, in another directory
	r2 := os.execute('cd ${os.quoted_path(dir)} && ${cc} -o again ${os.quoted_path(os.join_path(kit,
		'libcx-cli.a'))} @${os.quoted_path(os.join_path(kit, 'link.args'))}')
	assert r2.exit_code == 0, 'the kit links a dynamic-only -l: ${r2.output}\nlink.args:\n${largs}'
}
