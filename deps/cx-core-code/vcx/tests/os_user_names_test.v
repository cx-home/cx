module main

import os
import testenv

// os_user_names_test.v — cx-home/cx-core-code#150 and #151.
// #151: [$env:username] names the user the process runs as, equal to `id -un`
// in the same environment (it answered getlogin(3)'s session login name: root
// under a launchd-started session where id -un reads box-2).
// #150: [$io:stat] carries `owner` and `group` (io.md §3.5), the names `ls -l`
// prints, for a file, a directory and a symlink's target (it carried neither).

fn cx_eval(grant string, prog string) string {
	r := os.execute('${os.quoted_path(testenv.cx_bin())} ${grant} -e ${os.quoted_path(prog)}')
	assert r.exit_code == 0, r.output
	return r.output.trim_space().trim("'")
}

fn sh_line(cmd string) string {
	r := os.execute(cmd)
	assert r.exit_code == 0, r.output
	return r.output.trim_space()
}

fn test_username_is_the_effective_user() {
	got := cx_eval('--allow-env', "[?lib 'cx-stdlib/env' as=env] [\$env:username]")
	assert got == sh_line('id -un'), 'env:username ${got}, id -un ${sh_line('id -un')}'
}

// the owner and group `stat` prints for what `path` resolves to
fn ls_owner_group(path string) string {
	$if macos {
		return sh_line("/usr/bin/stat -L -f '%Su %Sg' ${os.quoted_path(path)}")
	} $else {
		return sh_line("stat -L -c '%U %G' ${os.quoted_path(path)}")
	}
}

fn cx_owner_group(path string) string {
	prog := "[?lib 'cx-stdlib/io' as=io] [?let [= \$s [\$io:stat '${path}']] [\$strings:join ([?else \$s@owner 'absent'], ' ', [?else \$s@group 'absent']) '']]"
	return cx_eval('--allow-read', "[?lib 'cx-stdlib/strings' as=strings] " + prog)
}

fn test_stat_names_owner_and_group_of_a_file_a_directory_and_a_link_target() {
	root := os.join_path(os.temp_dir(), 'cx_stat150_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(os.join_path(root, 'd')) or { panic(err) }
	f := os.join_path(root, 'f.txt')
	os.write_file(f, 'x') or { panic(err) }
	l := os.join_path(root, 'l')
	os.symlink(f, l) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	for p in [f, os.join_path(root, 'd'), l] {
		want := ls_owner_group(p)
		got := cx_owner_group(p)
		assert got == want, '${p}: cx ${got}, stat ${want}'
	}
	// a system path owned by another user names that user, not the caller
	$if macos {
		assert cx_owner_group('/usr/bin') == ls_owner_group('/usr/bin')
	}
}
