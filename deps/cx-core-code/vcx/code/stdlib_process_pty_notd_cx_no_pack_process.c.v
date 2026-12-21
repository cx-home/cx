@[has_globals]
module code

import cx
import os
import time as vtime

// stdlib_process_pty.c.v — real pseudo-terminal support (process.md §3.6),
// built on openpty(3) + posix_spawn(3).
//
// spawn-pty allocates a fresh pty with openpty() (master+slave), then launches
// the child with posix_spawn(): file actions dup2 the slave onto the child's
// stdin/stdout/stderr (so the child sees a real tty — isatty is true) and the
// POSIX_SPAWN_SETSID attribute makes the child a new session leader. The parent
// keeps the bidirectional master fd; the `pty` accessor returns one io-style
// handle over it. A posix_spawn child is launched WITHOUT the parent ever being
// in a forked-without-exec state (posix_spawn forks+execs internally in libc),
// so — unlike a raw forkpty() from V — it does not perturb the V/Boehm runtime
// (no SIGTRAP, no GC marker fixup, no _exit hook). The child's lifecycle runs on
// the bare pid (waitpid/kill), since it is not an os.Process.
//
// POSIX only. openpty lives in libutil (darwin: libSystem; linux: -lutil);
// posix_spawn is in libc. On a platform without these (windows / wasm) the call
// site is comptime-excluded and spawn-pty raises CXER4009 (process.md §4.9).

#flag linux -lutil
#include "cx_pty.c"

// The openpty + posix_spawn machinery lives in the cx_pty.h C shim (it uses the
// real system types internally); V calls just these two uniquely-named wrappers.
// cx_spawn_pty returns the child pid (>0), or -1 (openpty) / -2 (posix_spawn) /
// -3 (no pty facility on this platform) / -4 (the pump could not start); it
// writes the master fd to out_master (the child's input), the pump's read end
// to out_read (the child's output, drained as it is written — #1125) and the
// pump's stop descriptor to out_stop.
fn C.cx_spawn_pty(path &char, argv voidptr, envp voidptr, rows u16, cols u16, cwd &char, out_master &int, out_read &int, out_stop &int) int
fn C.cx_pty_set_winsize(fd int, rows u16, cols u16)

// cx_spawn_ctl starts a `run` / `spawn` child or a pipeline stage (process.md
// §3.1–§3.3) with the streams `ctl` names (1 stdin, 2 stdout, 4 stderr) on fresh
// pipes and the rest inherited, a fresh process group when `pgroup` is non-zero,
// `nlim` limits of its own (§3.8: lim_res[k] with lim_val[2k] soft and
// lim_val[2k+1] hard), descriptors 0-2 and nothing else (§4.4,
// cx-home/cx-core-code#174), and reports a failed start to the caller (#1611,
// #1630): the child pid (>0) with the parent ends in out_fds (-1 for an unpiped
// stream), or -1 (pipe, errno in out_err[0]) / -2 (the start: out_err[0] the
// errno, out_err[1] 0 for the exec, k+1 for limit k) / -3 (no shim here; take
// the os.Process path).
fn C.cx_spawn_ctl(path &char, argv voidptr, envp voidptr, cwd &char, ctl int, pgroup int, nlim int, lim_res &int, lim_val &u64, out_fds &int, out_err &int) int

// cx_sig_by_name answers THIS platform's number for a §3.4 signal atom, or -1
// (cx-private#1832).
fn C.cx_sig_by_name(n &char) int

// cx_wait4_usage is waitpid with the reaped child's usage (cx-private#1949): out[0] user ns,
// out[1] system ns, out[2] peak resident set in bytes, written only when a child was
// reaped. cx_proc_rss is a running process's resident set in bytes; -1 unreadable, -2
// no reading on this platform.
fn C.cx_wait4_usage(pid int, status &int, options int, out &i64) int
fn C.cx_proc_rss(pid int) i64

const wnohang = 1

// proc_pty_supported reports whether this build target has the pty facility.
fn proc_pty_supported() bool {
	$if linux || macos || freebsd || openbsd || netbsd || dragonfly {
		return true
	} $else {
		return false
	}
}

// proc_spawn_pty spawns argv attached to a fresh pty (process.md §3.6). Returns
// the [proc] handle element, or CXER4009 (no pty facility) / CXER4010 (pty
// alloc / spawn failed) / the argv/cwd faults shared with spawn. args layout
// matches spawn: [0]=argv [1]=env [2]=env-clear [3]=cwd [5]=search-path
// [7]=rows [8]=cols.
fn proc_spawn_pty(args []cx.Node, rows int, cols int) cx.Node {
	if !proc_pty_supported() {
		return mk_err('cx-err:CXER4009', 'E_PROC_PTY_UNSUPPORTED: no pty facility on this platform')
	}
	argv := proc_argv(args[0]) or {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: spawn-pty expects argv::[sequence string]')
	}
	if argv.len == 0 {
		return mk_err('cx-err:CXER4006', 'E_PROC_INVALID_ARGV: empty argv')
	}
	search_path := if args.len > 5 { proc_arg_bool_def(args[5], true) } else { true }
	// Composed BEFORE resolution, because §4.1 resolves a separator-free argv[0]
	// against the child's PATH when `$env` names it (#1052) — and the same value
	// becomes the envp block below, so the pty child is resolved against exactly
	// the environment it is handed.
	child_env := proc_child_env_args(args)
	exec_path, rerr, ok := proc_resolve_exec(argv[0], search_path, child_env, if args.len > 3 {
		proc_arg_str(args[3]) or { '' }
	} else {
		''
	})
	if !ok {
		return rerr
	}
	cwd := if args.len > 3 { proc_arg_str(args[3]) or { '' } } else { '' }
	if cwd != '' && !os.is_dir(cwd) {
		return mk_err('cx-err:CXER4001', 'E_PROC_NOT_FOUND: cwd ${cwd}: no such directory')
	}
	// C argv + envp arrays (NULL-terminated char* vectors). A V string that is
	// a slice of a larger buffer carries no NUL at .len, so each is CLONED
	// (clone() writes the terminator) and the clones outlive the posix_spawn
	// call in cstrs — as proc_child_start does.
	mut cstrs := []string{cap: argv.len + 8}
	mut cargv := []&char{}
	for a in argv {
		ac := a.clone()
		cstrs << ac
		cargv << &char(ac.str)
	}
	cargv << &char(unsafe { nil })
	envp := proc_build_envp(child_env)
	mut cenvp := []&char{}
	for e in envp {
		ec := e.clone()
		cstrs << ec
		cenvp << &char(ec.str)
	}
	cenvp << &char(unsafe { nil })

	cwd_s := cwd.clone()
	exec_s := exec_path.clone()
	cwd_c := if cwd != '' { &char(cwd_s.str) } else { &char(unsafe { nil }) }
	mut master := -1
	mut pump_read := -1
	mut pump_stop := -1
	pty_t0 := i64(vtime.sys_mono_now())
	pid := C.cx_spawn_pty(&char(exec_s.str), voidptr(cargv.data), voidptr(cenvp.data),
		u16(rows), u16(cols), cwd_c, &master, &pump_read, &pump_stop)
	if pid == -3 {
		return mk_err('cx-err:CXER4009', 'E_PROC_PTY_UNSUPPORTED: no pty facility on this platform')
	}
	if pid < 0 {
		return mk_err('cx-err:CXER4010', 'E_PROC_PTY_ALLOC_FAILED: pty spawn failed (rc=${pid})')
	}
	// The master end is OURS; no later exec has any use for it (#1124). Without
	// this a subsequent spawn inherits it and the pty's reader never sees the
	// hangup — the same class as the pipeline pipe ends.
	proc_fd_cloexec(master)
	mut h := &ProcHandle{
		proc:          unsafe { nil }
		argv:          argv
		is_open:       true
		is_pty:        true
		native_pty:    true
		pty_pid:       pid
		t0_ns:         pty_t0
		pty_master_fd: master
		pty_read_fd:   pump_read
		pty_stop_fd:   pump_stop
		rows:          rows
		cols:          cols
	}
	id := proc_register(h)
	return proc_handle_element_pty(id, h)
}

// proc_build_envp renders an ALREADY-COMPOSED child environment as the
// NULL-terminated "KEY=VALUE" block posix_spawn wants. It used to re-derive
// §4.2's layering itself — a second copy of proc_env_base + proc_env_overlay,
// living in a different file from the one the os.Process path used — and #1052
// removed it: the composition now happens once, in proc_child_env, and this
// function only formats the result. A second copy would be a second chance to
// disagree about what the child's environment is, which after #1052 is also a
// disagreement about which BINARY the child runs (§4.1 resolves against it).
//
// `vars` is the full environment on every path, including the plain
// inherit-the-parent case, so the pty child is handed the same explicit block it
// always was — `ProcChildEnv.explicit` gates set_environment on the os.Process
// path, not this one, because posix_spawn has no "inherit" mode to fall back to.
fn proc_build_envp(e ProcChildEnv) []string {
	mut out := []string{}
	for k, v in e.vars {
		out << '${k}=${v}'
	}
	return out
}

// proc_handle_element_pty builds the [proc] handle element for a pty child.
fn proc_handle_element_pty(id int, h &ProcHandle) cx.Node {
	mut argv_items := []cx.Node{}
	for a in h.argv {
		argv_items << proc_str(a)
	}
	return cx.mk_element(cx.Element{
		name:  'proc'
		attrs: [
			proc_attr('handle', cx.sv_of(i64(id))),
			proc_attr('pid', cx.sv_of(i64(h.pty_pid))),
			proc_attr('state', cx.sv_of('running')),
			proc_attr('pty', cx.sv_of(true)),
		]
		items: [cx.mk_element(cx.Element{ name: 'argv', items: argv_items })]
	})
}

// proc_pty_status_code decodes a waitpid status into an exit code: a normal
// exit yields WEXITSTATUS; a signalled child the 128+signal convention.
fn proc_pty_status_code(status int) int {
	if (status & 0x7f) == 0 {
		return (status >> 8) & 0xff
	}
	return 128 + (status & 0x7f)
}

// proc_pty_reap reaps the pty child with wait4 (cx-private#1949: its CPU times and
// peak resident set come with the reap and are gone after it) — blocking, or not
// when `options` is wnohang. Once reaped, the status and usage are final and every
// later wait / poll answers them again rather than waiting on a pid that is gone.
fn proc_pty_reap(mut h ProcHandle, options int) {
	if h.pty_reaped {
		return
	}
	mut status := 0
	mut usage := [i64(0), 0, 0]!
	r := C.cx_wait4_usage(h.pty_pid, &status, options, &usage[0])
	if r == h.pty_pid {
		h.pty_reaped = true
		h.pty_code = proc_pty_status_code(status)
		h.user_ns = usage[0]
		h.sys_ns = usage[1]
		h.peak_rss = usage[2]
		proc_usage_note(mut h)
	}
}

fn proc_pty_reap_nohang(mut h ProcHandle) {
	proc_pty_reap(mut h, wnohang)
}

// proc_pty_wait blocks on the pty child and returns its exit code.
fn proc_pty_wait(mut h ProcHandle) cx.Node {
	proc_pty_reap(mut h, 0)
	return proc_int(i64(h.pty_code))
}

// proc_pty_poll is non-blocking: absence (still running) or the exit code.
fn proc_pty_poll(mut h ProcHandle) cx.Node {
	proc_pty_reap(mut h, wnohang)
	if !h.pty_reaped {
		return proc_empty() // still running → absence (§9.1.2), not null
	}
	return proc_int(i64(h.pty_code))
}

// proc_pty_wait_timeout blocks up to ms; exit code or absence.
fn proc_pty_wait_timeout(mut h ProcHandle, ms i64) cx.Node {
	deadline := vtime.ticks() + ms
	for {
		proc_pty_reap(mut h, wnohang)
		if h.pty_reaped {
			return proc_int(i64(h.pty_code))
		}
		if vtime.ticks() >= deadline {
			break
		}
		vtime.sleep(2 * vtime.millisecond)
	}
	return proc_empty()
}

// proc_rss_of_pid is a running process's resident set now, in bytes (cx_proc_rss:
// darwin proc_pidinfo, Linux /proc/PID/statm, Windows the working set); -1 when it
// cannot be read (the process is gone), -2 when this platform has no reading.
fn proc_rss_of_pid(pid int) i64 {
	return C.cx_proc_rss(pid)
}

// proc_pty_signal delivers a signal to the pty child by pid (§3.4).
fn proc_pty_signal(h &ProcHandle, atom string) cx.Node {
	num := proc_signal_num(atom) or {
		return mk_err('cx-err:CXER4004', 'E_PROC_SIGNAL_UNSUPPORTED: :${atom}')
	}
	C.kill(h.pty_pid, num)
	return proc_null()
}

// proc_pty_set_winsize resizes the pty via TIOCSWINSZ on the master fd, which
// delivers SIGWINCH to the child's foreground group (process.md §4.8). The
// ioctl request number is platform-specific.
fn proc_pty_set_winsize(fd int, rows int, cols int) {
	C.cx_pty_set_winsize(fd, u16(rows), u16(cols))
}

// proc_pty_close closes the master fd, stops the pump (#1125) and reaps the
// child (idempotent). The pump's read end belongs to the [file role=pty-master]
// handle once the `pty` accessor registered it; until then it is ours.
fn proc_pty_close(mut h ProcHandle) {
	// The [file role=pty-master] handle closes with the process's stdio (§3.2
	// close): its pump read end is ours to close, and the master its writes
	// went to is closed below, so a later write is refused by name rather than
	// reaching whatever file reuses that descriptor number (REFUTE-1 p04).
	if h.pty_id != 0 {
		io_close_pty_master(h.pty_id)
	}
	if h.pty_stop_fd >= 0 {
		os.fd_close(h.pty_stop_fd)
		h.pty_stop_fd = -1
	}
	if h.pty_id == 0 && h.pty_read_fd >= 0 {
		os.fd_close(h.pty_read_fd)
		h.pty_read_fd = -1
	}
	if h.pty_master_fd >= 0 {
		os.fd_close(h.pty_master_fd)
		h.pty_master_fd = -1
	}
	proc_pty_reap(mut h, wnohang)
	h.is_open = false
}
