// cx_pty.h - C shim for cx-stdlib/process spawn-pty (process.md section 3.6)
// and for every other child: run, spawn and the pipeline stage (sections
// 3.1-3.3, cx_spawn_ctl).
//
// Wraps openpty(3) + posix_spawn(3) behind three uniquely-named functions so the
// V side declares only cx_spawn_pty / cx_pty_set_winsize / cx_spawn_ctl and never the system
// posix_spawn/openpty prototypes (declaring those from V clashes with the SDK
// headers' restrict/const-qualified signatures). The opaque posix_spawn types
// and the real system types live entirely in C here. Parameter types are plain
// (char*/void*/int) to match V's emitted extern prototype exactly.
//
// POSIX only; where openpty/posix_spawn are absent (windows/wasm) the bodies
// compile away and cx_spawn_pty returns -3 (the V caller maps that to CXER4009);
// cx_spawn_ctl returns -3 there too, and its caller takes the os.Process path.
#ifndef CX_PTY_H
#define CX_PTY_H

#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__) || defined(__DragonFly__) || defined(__linux__)

#if defined(__linux__)
#include <pty.h>
#else
#include <util.h>
#endif
#include <spawn.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <termios.h>
#include <sys/ioctl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <sys/types.h>
#include <sys/time.h>
#include <sys/resource.h>
#include <sys/wait.h>
#if defined(__APPLE__)
#include <libproc.h>
#endif
#if defined(__linux__)
#include <sys/syscall.h>
#endif

// The pty pump (cx-private#1125). A child's output waits in the pty's queue
// until the master reads it, and on macOS the child's exit discards what is
// still queued once a short drain wait (about half a second) runs out: a
// parent that read the master LATE - a parent under load, or one that reaped
// the child first - read nothing. And the parent cannot simply keep a slave
// descriptor open to stop the discard: the child's exit then waits for the
// queue to drain with no bound, so `wait` before a read never returns.
//
// So the parent drains the master as the child writes. One thread per pty
// child (cx_pty_pump_run) reads the master into a buffer and hands the bytes
// to a pipe; the [file role=pty-master] handle reads that pipe and writes the
// master. What the child wrote is in the parent the moment it was written,
// so the child's exit has nothing to discard and nothing to wait for. The
// pipe keeps the master's two other properties: it is a selectable
// descriptor (term:select, DP4 (h)), and it reaches EOF when the child is
// done (section 3.6) - the pump closes it once the master answers EOF (the
// last slave closed) or EIO (Linux), after handing over every byte.
//
// Back-pressure stays a pty's: the pump holds at most CX_PTY_PUMP_CAP bytes
// the parent has not read (plus the pipe's own buffer); past that it stops
// reading the master and the child's writes block, as they would on a pty
// nobody reads. The pump stops when (a) the master is done, (b) the stop
// descriptor's write end closes (the proc handle's close, section 3.2), or
// (c) the reading end of the pipe is gone (EPIPE). It owns a DUPLICATE of the
// master, so the proc handle's own close of the master can never hand the
// pump a reused descriptor number.
#define CX_PTY_PUMP_CAP (1 << 20)

struct cx_pty_pump {
    int master; // the pump's own dup of the master
    int out;    // the pipe's write end
    int stop;   // the stop pipe's read end
};

static void *cx_pty_pump_run(void *arg) {
    struct cx_pty_pump *p = (struct cx_pty_pump *)arg;
    sigset_t block;
    sigemptyset(&block);
    sigaddset(&block, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &block, NULL);
    char *buf = (char *)malloc(CX_PTY_PUMP_CAP);
    size_t len = 0;
    int master_done = (buf == NULL);
    for (;;) {
        struct pollfd ps[3];
        int n = 0, im = -1, io = -1;
        int want_read = !master_done && len < CX_PTY_PUMP_CAP;
        if (want_read) { im = n; ps[n].fd = p->master; ps[n].events = POLLIN; ps[n].revents = 0; n++; }
        if (len > 0) { io = n; ps[n].fd = p->out; ps[n].events = POLLOUT; ps[n].revents = 0; n++; }
        if (n == 0)
            break; // the master is done and every byte was handed over
        int is = n;
        ps[n].fd = p->stop; ps[n].events = POLLIN; ps[n].revents = 0; n++;
        int r = poll(ps, (nfds_t)n, -1);
        if (r < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (ps[is].revents)
            break; // the proc handle closed
        if (im >= 0 && ps[im].revents) {
            ssize_t k = read(p->master, buf + len, CX_PTY_PUMP_CAP - len);
            if (k > 0)
                len += (size_t)k;
            else if (k == 0 || (errno != EINTR && errno != EAGAIN))
                master_done = 1; // EOF (macOS: the last slave closed) or EIO (Linux)
        }
        if (io >= 0 && ps[io].revents) {
            ssize_t w = write(p->out, buf, len);
            if (w > 0) {
                memmove(buf, buf + w, len - (size_t)w);
                len -= (size_t)w;
            } else if (w < 0 && errno != EINTR && errno != EAGAIN) {
                break; // EPIPE: nobody reads the pty handle any more
            }
        }
    }
    free(buf);
    close(p->out);
    close(p->master);
    close(p->stop);
    free(p);
    return NULL;
}

// cx_pty_pump_start starts the pump on `master`. Returns 0 and writes the
// pipe's read end to out_read and the stop pipe's write end to out_stop
// (both FD_CLOEXEC; the master stays the caller's), or -1.
static int cx_pty_pump_start(int master, int *out_read, int *out_stop) {
    int data[2] = {-1, -1}, stop[2] = {-1, -1};
    struct cx_pty_pump *p = NULL;
    int mdup = -1;
    if (pipe(data) != 0)
        goto fail;
    if (pipe(stop) != 0)
        goto fail;
    mdup = fcntl(master, F_DUPFD_CLOEXEC, 3);
    if (mdup < 0)
        goto fail;
    for (int i = 0; i < 2; i++) {
        fcntl(data[i], F_SETFD, FD_CLOEXEC);
        fcntl(stop[i], F_SETFD, FD_CLOEXEC);
    }
    fcntl(data[1], F_SETFL, fcntl(data[1], F_GETFL) | O_NONBLOCK);
#ifdef F_SETNOSIGPIPE
    // A write into the pipe after the reader closed it answers EPIPE and must not
    // signal the process: on macOS SIGPIPE from a pipe write reaches the whole
    // process whatever the pump thread's mask says (REFUTE-1 p05b, exit 141).
    fcntl(data[1], F_SETNOSIGPIPE, 1);
#endif
    p = (struct cx_pty_pump *)malloc(sizeof(struct cx_pty_pump));
    if (!p)
        goto fail;
    p->master = mdup;
    p->out = data[1];
    p->stop = stop[0];
    pthread_attr_t attr;
    pthread_t t;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    int rc = pthread_create(&t, &attr, cx_pty_pump_run, p);
    pthread_attr_destroy(&attr);
    if (rc != 0)
        goto fail;
    *out_read = data[0];
    *out_stop = stop[1];
    return 0;
fail:
    free(p);
    if (mdup >= 0) close(mdup);
    for (int i = 0; i < 2; i++) {
        if (data[i] >= 0) close(data[i]);
        if (stop[i] >= 0) close(stop[i]);
    }
    return -1;
}

// ── cx_start: the one start of every child (cx-home/cx-core-code#174) ──────
//
// A child holds descriptors 0, 1 and 2 and nothing else (process.md §4.4): no
// pipe, socket or file this process has open reaches it, whether or not its
// descriptor is close-on-exec. Two consequences made this a contract and not
// tidiness: every child carried every descriptor the program held (a profile
// gate's shard leaked ~650 pipes into each child it ran), and a `$limits`
// child whose nofile is below the descriptors it inherited cannot start —
// macOS /bin/sh aborts at start (SIGABRT) with descriptors open above its
// soft limit.
//
// fds[i] is the descriptor put on stream i (0 stdin, 1 stdout, 2 stderr), or
// -1 for the parent's own stream i, inherited. flags: CX_START_PGROUP makes
// the child the leader of a fresh process group (setpgid(0, 0)),
// CX_START_SETSID of a fresh session. lim names nlim resource limits set in
// the child before the exec, {resource, soft, hard} each, so this process's
// own never move (process.md §3.8).
//
// Two paths. Without limits, posix_spawn closes the rest itself — macOS's
// POSIX_SPAWN_CLOEXEC_DEFAULT with the inherited streams named by
// posix_spawn_file_actions_addinherit_np, glibc 2.34's
// posix_spawn_file_actions_addclosefrom_np(3) — and reports a failed exec as
// its return value. A child with limits (posix_spawn has no setrlimit action),
// or a libc with neither facility, is forked: the child sets its limits and
// closes the rest before the exec, and reports a failure in between through a
// close-on-exec pipe, so that path also tells a failed start from a program
// that ran and exited 127. On macOS the forked child's exec is posix_spawn
// with POSIX_SPAWN_SETEXEC, so the kernel closes the rest there as well; its
// file actions and attributes are built before the fork, and the child calls
// only setrlimit, posix_spawn, write and _exit. Elsewhere the child calls
// setsid/setpgid, dup2, chdir, close_range or close, setrlimit, execve,
// write and _exit — async-signal-safe calls only.
//
// Returns the child pid (>0), or -2 with out_err[0] the errno and out_err[1]
// the step that failed: 0 the exec (or the spawn), k+1 limit k's setrlimit.
#define CX_START_PGROUP 1
#define CX_START_SETSID 2

#if defined(__APPLE__) || (defined(__GLIBC__) && (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 34)))
#define CX_SPAWN_CLOSES_REST 1
#else
#define CX_SPAWN_CLOSES_REST 0
#endif

#if defined(POSIX_SPAWN_SETSID)
#define CX_SPAWN_HAS_SETSID 1
#else
#define CX_SPAWN_HAS_SETSID 0
#endif

struct cx_start_limit {
    int resource;
    unsigned long long soft;
    unsigned long long hard;
};

#if defined(__APPLE__) || CX_SPAWN_CLOSES_REST
// the file actions and attributes of a child whose exec closes the rest
static void cx_start_actions(posix_spawn_file_actions_t *fa, posix_spawnattr_t *attr,
                             const int fds[3], char *cwd, int flags, short extra) {
    int i;
    short sf = extra;
    posix_spawn_file_actions_init(fa);
    posix_spawnattr_init(attr);
    for (i = 0; i < 3; i++) {
        if (fds[i] >= 0)
            posix_spawn_file_actions_adddup2(fa, fds[i], i);
#if defined(__APPLE__)
        else
            posix_spawn_file_actions_addinherit_np(fa, i);
#endif
    }
#if defined(__APPLE__)
    sf |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#else
    // after the dup2s, which read the descriptors it closes
    posix_spawn_file_actions_addclosefrom_np(fa, 3);
#endif
    if (cwd && cwd[0])
        posix_spawn_file_actions_addchdir_np(fa, cwd);
    if (flags & CX_START_PGROUP) {
        posix_spawnattr_setpgroup(attr, 0);
        sf |= POSIX_SPAWN_SETPGROUP;
    }
#if CX_SPAWN_HAS_SETSID
    if (flags & CX_START_SETSID)
        sf |= POSIX_SPAWN_SETSID;
#endif
    posix_spawnattr_setflags(attr, sf);
}
#endif

#if !defined(__APPLE__)
// closes every descriptor from lowfd up, before the limits are set (a lowered
// nofile must not hide a descriptor above it from the loop's bound)
static void cx_start_closefrom(int lowfd) {
#if defined(__GLIBC__) && (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 34))
    closefrom(lowfd);
#elif defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__) || defined(__DragonFly__)
    closefrom(lowfd);
#else
#if defined(__linux__) && defined(SYS_close_range)
    if (syscall(SYS_close_range, (unsigned int)lowfd, ~0U, 0) == 0)
        return;
#endif
    long top = sysconf(_SC_OPEN_MAX);
    if (top < 0 || top > (1L << 20))
        top = 1L << 20;
    for (long fd = lowfd; fd < top; fd++)
        close((int)fd);
#endif
}
#endif

static void cx_start_report(int fd, int step, int err) {
    int msg[2] = {step, err};
    ssize_t w = write(fd, msg, sizeof(msg));
    (void)w;
    _exit(127);
}

static int cx_start(char *path, void *argv, void *envp, char *cwd, const int fds[3],
                    int flags, int nlim, const struct cx_start_limit *lim, int *out_err) {
    int i;
    out_err[0] = 0;
    out_err[1] = 0;
#if CX_SPAWN_CLOSES_REST
    // (a libc without POSIX_SPAWN_SETSID starts a pty child on the fork path)
    if (nlim == 0 && (CX_SPAWN_HAS_SETSID || !(flags & CX_START_SETSID))) {
        posix_spawn_file_actions_t fa;
        posix_spawnattr_t attr;
        cx_start_actions(&fa, &attr, fds, cwd, flags, 0);
        pid_t pid = 0;
        int rc = posix_spawn(&pid, path, &fa, &attr, (char *const *)argv, (char *const *)envp);
        posix_spawn_file_actions_destroy(&fa);
        posix_spawnattr_destroy(&attr);
        if (rc != 0) {
            out_err[0] = rc;
            return -2;
        }
        return (int)pid;
    }
#endif
    int rep[2];
    if (pipe(rep) != 0) {
        out_err[0] = errno;
        return -2;
    }
    for (i = 0; i < 2; i++)
        fcntl(rep[i], F_SETFD, FD_CLOEXEC);
#if defined(__APPLE__)
    // the streams are put on 0/1/2 by the child itself, before its limits:
    // posix_spawn refuses (EBADF) a dup2 action whose source is above a nofile
    // the child has just lowered, so its actions only inherit 0/1/2
    static const int inherit3[3] = {-1, -1, -1};
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    cx_start_actions(&fa, &attr, inherit3, cwd, flags, POSIX_SPAWN_SETEXEC);
#endif
    pid_t pid = fork();
    int fork_err = errno;
    if (pid == 0) {
        close(rep[0]);
#if !defined(__APPLE__)
        if (flags & CX_START_SETSID)
            setsid();
        if (flags & CX_START_PGROUP)
            setpgid(0, 0);
#endif
        for (i = 0; i < 3; i++) {
            if (fds[i] < 0)
                continue;
            if (fds[i] == i)
                fcntl(i, F_SETFD, 0);
            else if (dup2(fds[i], i) < 0)
                cx_start_report(rep[1], 0, errno);
        }
        // the report pipe on 3, close-on-exec
        int r = rep[1];
        if (r != 3) {
            if (dup2(r, 3) < 0)
                cx_start_report(r, 0, errno);
            r = 3;
        }
        fcntl(r, F_SETFD, FD_CLOEXEC);
#if defined(__APPLE__)
        for (i = 0; i < nlim; i++) {
            struct rlimit rl = {(rlim_t)lim[i].soft, (rlim_t)lim[i].hard};
            if (setrlimit(lim[i].resource, &rl) != 0)
                cx_start_report(r, i + 1, errno);
        }
        // the exec, closing every descriptor but 0/1/2
        int rc = posix_spawn(NULL, path, &fa, &attr, (char *const *)argv, (char *const *)envp);
        cx_start_report(r, 0, rc);
#else
        if (cwd && cwd[0] && chdir(cwd) != 0)
            cx_start_report(r, 0, errno);
        cx_start_closefrom(4);
        for (i = 0; i < nlim; i++) {
            struct rlimit rl = {(rlim_t)lim[i].soft, (rlim_t)lim[i].hard};
            if (setrlimit(lim[i].resource, &rl) != 0)
                cx_start_report(r, i + 1, errno);
        }
        execve(path, (char *const *)argv, (char *const *)envp);
        cx_start_report(r, 0, errno);
#endif
    }
#if defined(__APPLE__)
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
#endif
    close(rep[1]);
    if (pid < 0) {
        close(rep[0]);
        out_err[0] = fork_err;
        return -2;
    }
    int msg[2];
    ssize_t n;
    do {
        n = read(rep[0], msg, sizeof(msg));
    } while (n < 0 && errno == EINTR);
    close(rep[0]);
    if (n == (ssize_t)sizeof(msg)) {
        int st;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {
        }
        out_err[0] = msg[1];
        out_err[1] = msg[0];
        return -2;
    }
    return (int)pid;
}

// Launch argv attached to a fresh pty and start its pump. Returns the child
// pid (>0) and writes the master fd to out_master (the parent writes the
// child's input there), the pump's read end to out_read (the child's output)
// and the pump's stop descriptor to out_stop; or -1 (openpty failed) / -2
// (posix_spawn failed) / -4 (the pump could not start; no child was
// launched). argv/envp are NULL-terminated char* vectors.
int cx_spawn_pty(char *path, void *argv, void *envp,
                 unsigned short rows, unsigned short cols,
                 char *cwd, int *out_master, int *out_read, int *out_stop) {

    int master = -1, slave = -1;
    struct winsize ws;
    ws.ws_row = rows;
    ws.ws_col = cols;
    ws.ws_xpixel = 0;
    ws.ws_ypixel = 0;
    if (openpty(&master, &slave, NULL, NULL, &ws) != 0)
        return -1;
    int pump_read = -1, pump_stop = -1;
    if (cx_pty_pump_start(master, &pump_read, &pump_stop) != 0) {
        close(slave);
        close(master);
        return -4;
    }
    int sfds[3] = {slave, slave, slave};
    int err[2];
    int pid = cx_start(path, argv, envp, cwd, sfds, CX_START_SETSID, 0, NULL, err);
    close(slave);
    if (pid < 0) {
        close(pump_stop); // the pump exits and closes its own descriptors
        close(pump_read);
        close(master);
        return -2;
    }
    *out_master = master;
    *out_read = pump_read;
    *out_stop = pump_stop;
    return pid;
}

// Resize the pty (delivers SIGWINCH to the child foreground group, section 4.8).
void cx_pty_set_winsize(int fd, unsigned short rows, unsigned short cols) {
    if (fd < 0)
        return;
    struct winsize ws;
    ws.ws_row = rows;
    ws.ws_col = cols;
    ws.ws_xpixel = 0;
    ws.ws_ypixel = 0;
    ioctl(fd, TIOCSWINSZ, &ws);
}

// Launch argv with the streams `ctl` names on fresh pipes and every other
// stream inherited - the one start of a process.md child that is not a pty:
// `run` (section 3.1), `spawn` (section 3.2) and a section 3.3 pipeline stage
// (#1611, RULED: RS-26; #1630, RULED: SHIP-1), through cx_start, so a failed
// EXEC comes back to the caller as -2: where a fork-then-execve child could
// only report it as its own exit status, the caller could not tell it apart
// from a program that ran, said nothing and exited 1. A program that vanished
// between the PATH walk and the exec, or whose #! interpreter is not there,
// failed to start, and the caller says so.
//
// `ctl` is a bit set over the three standard streams: 1 stdin, 2 stdout,
// 4 stderr. A stream whose bit is clear is the parent's own descriptor,
// inherited - which is how `:inherit` reaches the child, and how `:discard`
// and a file path do (the caller has staged them on its own descriptor for
// the duration of this call). `pgroup` non-zero makes the child the leader of
// a fresh process group (section 3.5). `nlim` limits {resource, soft, hard}
// are the child's own (section 3.8), set in the child before the exec.
//
// Every pipe end is first moved to a descriptor >= 3 marked FD_CLOEXEC, so no
// end can collide with the child's 0/1/2. On success returns the child pid
// (>0) and writes the PARENT ends to out_fds - [0] the stdin write end, [1]
// the stdout read end, [2] the stderr read end, -1 for a stream that was not
// piped. Otherwise returns -1 (a pipe could not be made, errno in
// out_err[0]) or -2 (the start failed: out_err[0] the errno, out_err[1] 0 for
// the exec, k+1 for limit k's setrlimit).
static int cx_spawn_hi_cloexec(int fd) {
    int nfd = fcntl(fd, F_DUPFD_CLOEXEC, 3);
    if (nfd < 0)
        return -1;
    close(fd);
    return nfd;
}

int cx_spawn_ctl(char *path, void *argv, void *envp, char *cwd, int ctl,
                 int pgroup, int nlim, int *lim_res, unsigned long long *lim_val,
                 int *out_fds, int *out_err) {
    int p[6] = {-1, -1, -1, -1, -1, -1};
    int i;
    out_err[0] = 0;
    out_err[1] = 0;
    out_fds[0] = -1;
    out_fds[1] = -1;
    out_fds[2] = -1;
    struct cx_start_limit lim[16];
    if (nlim < 0 || nlim > 16) {
        out_err[0] = EINVAL;
        return -1;
    }
    for (i = 0; i < nlim; i++) {
        lim[i].resource = lim_res[i];
        lim[i].soft = lim_val[2 * i];
        lim[i].hard = lim_val[2 * i + 1];
    }
    for (i = 0; i < 3; i++) {
        if (!(ctl & (1 << i)))
            continue;
        if (pipe(&p[2 * i]) != 0) {
            out_err[0] = errno;
            goto fail;
        }
    }
    for (i = 0; i < 6; i++) {
        if (p[i] < 0)
            continue;
        int nfd = cx_spawn_hi_cloexec(p[i]);
        if (nfd < 0) {
            out_err[0] = errno;
            goto fail;
        }
        p[i] = nfd;
    }
    // the child's ends: [0] stdin read, [3] stdout write, [5] stderr write
    int cfds[3] = {p[0], p[3], p[5]};
    int pid = cx_start(path, argv, envp, cwd, cfds, pgroup ? CX_START_PGROUP : 0, nlim, lim, out_err);
    if (p[0] >= 0)
        close(p[0]);
    if (p[3] >= 0)
        close(p[3]);
    if (p[5] >= 0)
        close(p[5]);
    if (pid < 0) {
        if (p[1] >= 0)
            close(p[1]);
        if (p[2] >= 0)
            close(p[2]);
        if (p[4] >= 0)
            close(p[4]);
        return -2;
    }
    out_fds[0] = p[1];
    out_fds[1] = p[2];
    out_fds[2] = p[4];
    return pid;
fail:
    for (i = 0; i < 6; i++)
        if (p[i] >= 0)
            close(p[i]);
    return -1;
}

// cx_sig_by_name maps process.md's portable signal atoms to THIS platform's
// numbers: SIGUSR1/SIGUSR2/SIGSTOP/SIGCONT differ between Linux and the BSDs
// (macOS SIGUSR1 is 30; 10 is SIGBUS there) - cx-private#1832. -1 when the
// name has none.
int cx_sig_by_name(char *n) {
    if (!n) return -1;
    if (strcmp(n, "term") == 0) return SIGTERM;
    if (strcmp(n, "kill") == 0) return SIGKILL;
    if (strcmp(n, "int") == 0) return SIGINT;
    if (strcmp(n, "hup") == 0) return SIGHUP;
    if (strcmp(n, "usr1") == 0) return SIGUSR1;
    if (strcmp(n, "usr2") == 0) return SIGUSR2;
    if (strcmp(n, "stop") == 0) return SIGSTOP;
    if (strcmp(n, "cont") == 0) return SIGCONT;
    return -1;
}


// cx_wait4_usage is waitpid with the reaped child's resource usage
// (cx-private#1949): a pty child is not an os.Process, so its reap is ours, and
// the rusage the kernel hands to wait4 at that reap is gone after it. out[0]
// user ns, out[1] system ns, out[2] peak resident set in bytes (ru_maxrss is
// bytes on darwin, KiB elsewhere); out is written only when a child was reaped.
int cx_wait4_usage(int pid, int *status, int options, long long *out) {
    struct rusage ru;
    memset(&ru, 0, sizeof(ru));
    int ret = wait4(pid, status, options, &ru);
    if (ret > 0) {
        out[0] = (long long)ru.ru_utime.tv_sec * 1000000000LL + (long long)ru.ru_utime.tv_usec * 1000LL;
        out[1] = (long long)ru.ru_stime.tv_sec * 1000000000LL + (long long)ru.ru_stime.tv_usec * 1000LL;
#if defined(__APPLE__)
        out[2] = (long long)ru.ru_maxrss;
#else
        out[2] = (long long)ru.ru_maxrss * 1024LL;
#endif
    }
    return ret;
}

// cx_proc_rss is a running process's resident set now, in bytes (cx-private#1949:
// `$process:rss`, so a harness stops a child past a memory cap without `ps`):
// darwin proc_pidinfo(PROC_PIDTASKINFO) — the figure `ps -o rss` prints — and
// Linux /proc/PID/statm's resident pages. -1 when it cannot be read (the process
// is gone), -2 on a platform with neither.
long long cx_proc_rss(int pid) {
#if defined(__APPLE__)
    struct proc_taskinfo ti;
    int n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, (int)sizeof(ti));
    if (n != (int)sizeof(ti)) return -1;
    return (long long)ti.pti_resident_size;
#elif defined(__linux__)
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/statm", pid);
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    long long size = 0, resident = 0;
    int got = fscanf(f, "%lld %lld", &size, &resident);
    fclose(f);
    if (got != 2) return -1;
    return resident * (long long)sysconf(_SC_PAGESIZE);
#else
    (void)pid;
    return -2;
#endif
}

#else // no pty facility (windows / wasm)

#include <string.h>
#if defined(_WIN32) && !defined(__TINYC__)
#include <windows.h>
#ifndef PSAPI_VERSION
#define PSAPI_VERSION 2
#endif
#include <psapi.h>
#endif

int cx_spawn_pty(char *path, void *argv, void *envp,
                 unsigned short rows, unsigned short cols,
                 char *cwd, int *out_master, int *out_read, int *out_stop) {
    (void)path; (void)argv; (void)envp; (void)rows; (void)cols; (void)cwd; (void)out_master;
    (void)out_read; (void)out_stop;
    return -3;
}
void cx_pty_set_winsize(int fd, unsigned short rows, unsigned short cols) {
    (void)fd; (void)rows; (void)cols;
}

int cx_spawn_ctl(char *path, void *argv, void *envp, char *cwd, int ctl,
                 int pgroup, int nlim, int *lim_res, unsigned long long *lim_val,
                 int *out_fds, int *out_err) {
    (void)path; (void)argv; (void)envp; (void)cwd; (void)ctl; (void)pgroup;
    (void)nlim; (void)lim_res; (void)lim_val;
    out_fds[0] = -1;
    out_fds[1] = -1;
    out_fds[2] = -1;
    out_err[0] = 0;
    out_err[1] = 0;
    return -3;
}
int cx_sig_by_name(char *n) {
    (void)n;
    return -1;
}

int cx_wait4_usage(int pid, int *status, int options, long long *out) {
    (void)pid; (void)status; (void)options; (void)out;
    return -1;
}
// Windows: the working set of a process this program may query (cx-private#1949);
// -1 when it cannot be opened (gone), -2 where there is no reading (wasm).
#if defined(_WIN32) && !defined(__TINYC__)
long long cx_proc_rss(int pid) {
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
    if (!h) return -1;
    PROCESS_MEMORY_COUNTERS pmc;
    memset(&pmc, 0, sizeof(pmc));
    pmc.cb = sizeof(pmc);
    long long r = -1;
    if (K32GetProcessMemoryInfo(h, &pmc, sizeof(pmc))) r = (long long)pmc.WorkingSetSize;
    CloseHandle(h);
    return r;
}
#else
long long cx_proc_rss(int pid) {
    (void)pid;
    return -2;
}
#endif

#endif
#endif // CX_PTY_H
