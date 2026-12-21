module picoev

#include <sys/resource.h>

$if macos {
	#include <sys/sysctl.h>
}

fn C.getrlimit(resource i32, rlp voidptr) i32

fn C.setrlimit(resource i32, rlp voidptr) i32

fn C.sysctlbyname(name &char, oldp voidptr, oldlenp &usize, newp voidptr, newlen usize) i32

// raise_open_file_limit lifts the process's soft RLIMIT_NOFILE to the reactors'
// capacity (max_fds) or the hard limit, whichever is lower (on macOS also
// kern.maxfilesperproc, the most setrlimit accepts there), before a server binds
// (http.md §3.5, Open-file limit). An accept past the soft limit fails with EMFILE, so a server
// started under a shell's or launchd's default (256 on macOS, often 1,024 on
// Linux) held that many connections whatever max-connections said — the
// cx-examples http-json-echo workload at 10,000 connections, run under a soft
// limit of 2,560, dropped ~17x as many as gunicorn's one-worker-per-core
// (cx-private#1869). Go's runtime lifts the same limit at start-up. The hard
// limit is never raised, and a soft limit already at or above the target stays.
// A failed getrlimit/setrlimit leaves the limit as it was: the server still
// runs, bounded as before.
fn raise_open_file_limit() {
	mut lim := [2]u64{} // rlim_cur, rlim_max: rlim_t is 64-bit on every nix target V builds for
	if C.getrlimit(i32(C.RLIMIT_NOFILE), voidptr(&lim[0])) != 0 {
		return
	}
	mut want := u64(max_fds)
	if lim[1] < want {
		want = lim[1]
	}
	$if macos {
		mut per := i32(0)
		mut n := usize(sizeof(i32))
		if C.sysctlbyname(c'kern.maxfilesperproc', voidptr(&per), &n, unsafe { nil }, 0) == 0
			&& per > 0 && u64(per) < want {
			want = u64(per)
		}
	}
	if lim[0] >= want {
		return
	}
	lim[0] = want
	C.setrlimit(i32(C.RLIMIT_NOFILE), voidptr(&lim[0]))
}
