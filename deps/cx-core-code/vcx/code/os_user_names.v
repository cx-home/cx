module code

import os

// cx-home/cx-core-code#150 and #151: the names the user and group databases
// give a uid and a gid. `io:stat` names a file's owner and group with them
// (io.md §3.5, `ls -l`'s columns), and `env:username` names the user the
// process runs as -- getpwuid(geteuid()), as `id -un` does -- never
// getlogin(3)'s login name of the session's controlling terminal, which a
// launchd- or daemon-started session hands to whoever owns the session.
// The reentrant getpwuid_r/getgrgid_r forms: a [par] worker may stat while
// another reads the username.

$if !windows {
	#include <pwd.h>
	#include <grp.h>
}

struct C.passwd {
	pw_name &char
}

struct C.group {
	gr_name &char
}

fn C.getpwuid_r(uid u32, pwd &C.passwd, buf &char, buflen usize, result &&C.passwd) int
fn C.getgrgid_r(gid u32, grp &C.group, buf &char, buflen usize, result &&C.group) int

// os_user_name answers the user name of `uid`, or none when the user
// database has no entry for it (or on Windows, which has no uid).
fn os_user_name(uid int) ?string {
	$if windows {
		return none
	} $else {
		mut pwd := unsafe { C.passwd{} }
		mut res := unsafe { &C.passwd(nil) }
		mut buf := []u8{len: 16384}
		rc := C.getpwuid_r(u32(uid), &pwd, unsafe { &char(buf.data) }, usize(buf.len), &res)
		if rc != 0 || isnil(res) || isnil(res.pw_name) {
			return none
		}
		return unsafe { cstring_to_vstring(res.pw_name) }
	}
}

// os_group_name answers the group name of `gid`, or none.
fn os_group_name(gid int) ?string {
	$if windows {
		return none
	} $else {
		mut grp := unsafe { C.group{} }
		mut res := unsafe { &C.group(nil) }
		mut buf := []u8{len: 16384}
		rc := C.getgrgid_r(u32(gid), &grp, unsafe { &char(buf.data) }, usize(buf.len), &res)
		if rc != 0 || isnil(res) || isnil(res.gr_name) {
			return none
		}
		return unsafe { cstring_to_vstring(res.gr_name) }
	}
}

// os_effective_user_name answers the name of the user the process runs as;
// the uid as text when the database has no entry, and on Windows the
// account name the OS reports.
fn os_effective_user_name() string {
	$if windows {
		return os.loginname() or { '' }
	} $else {
		uid := os.geteuid()
		return os_user_name(uid) or { uid.str() }
	}
}
