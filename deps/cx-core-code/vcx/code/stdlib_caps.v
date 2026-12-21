@[has_globals]
module code

import os
import sync

import cx

// stdlib_caps.v — capability-based effect enforcement (spec/03-approved/core/security.md).
//
// A CX evaluation runs under an explicit capability set; deny-by-default
// (no ambient authority). Any operation with external effect checks the
// active set at the effect point and raises E_CAP_DENIED (CXER0271) when
// the matching capability is absent — fail-closed, BEFORE any type/domain
// validation (§4).
//
// v1 carries the active set in a process-global behind a nil-default
// `voidptr` (the proven store/random pattern — `@[has_globals]` enables
// module-level state without the -enable-globals flag). nil = the empty
// set = pure-only (deny everything effectful). The host/CLI/runner sets it
// via the public `caps_set_*` surface before eval; `[?with-caps]` narrows
// it for a dynamic extent via save/restore.
//
// SCOPING (§6 C1, coarse v1): `net` host globs and `read` / `write` path
// roots are ENFORCED at the effect point (RULED: 1061-a); env names and
// allowed executables are not, so their `=RESOURCE` suffix REFUSES at every
// grant site rather than installing blanket authority behind a spelling that
// looks like a narrowing (#1059's posture, generalized).
//
// NORMALIZATION (L104, #713 item 3): the `--allow-all` opt-out is NOT a
// distinct state — it normalizes to the explicit full nine-grant set plus
// the `private_range_allowed` policy field (the one behavior the opt-out
// adds: bypassing the §4.5 private-range deny set). One canonical form,
// not two — load-bearing for the C4 caps-as-CX-value and the stream-5
// computation record.
//
// THREAD-SAFETY: the global is process-wide; parallel (`:par`) evaluation
// shares it. v1 enforcement targets the single-threaded conformance +
// CLI path. A per-evaluation (env-threaded) set is the documented
// follow-up if parallel effect isolation is needed.

const cap_denied_code = 'cx-err:CXER0271'

@[heap]
struct CapSet {
mut:
	// private_range_allowed is the L104 private-range-policy field: the
	// §4.5 private-range deny set is bypassed (the --allow-all opt-out's
	// one extra behavior beyond the explicit full grant set). Never set
	// by an explicit grant list; cleared by any narrowing.
	private_range_allowed bool
	read          bool
	write         bool
	net           bool
	env           bool
	clock         bool
	random        bool
	subprocess    bool
	eval          bool
	secret_reveal bool
	keychain      bool
	// ffi: loading a shared library and calling native code in process
	// (cx-core-code#185, cx-stdlib/ffi)
	ffi           bool
	// coarse scopes. read_roots / write_roots / net_hosts are ENFORCED
	// (caps_path_allowed, net_ssrf_check); env_names / exec_allow are not
	// and their grant spelling refuses (1061-a (6)).
	read_roots  []string
	write_roots []string
	// read_roots_os / write_roots_os — each root as the operating system
	// resolved its TYPED spelling when the grant was INSTALLED (caps_path_os),
	// index for index with the lexical lists above; a link retargeted after
	// the grant widens nothing (cx-core-code#49).
	read_roots_os  []string
	write_roots_os []string
	net_hosts      []string
	// net_denied — SCOPED denies installed by [?with-caps [deny net RESOURCE]]
	// (grammar [167a], #1332). Each entry is a `host[:port]` spec matched by
	// net_spec_matches, the same rule --allow-net uses. Deny wins over the
	// grant: a candidate matching any entry refuses CXER0271 at the net
	// effect point even when the process grant admits it.
	net_denied  []string
	env_names   []string
	exec_allow  []string
	// narrowed_from / narrowed_by are set ONLY on the set a command body's
	// `[effects]` narrowing installs (caps_push_effects_narrowed): the set it
	// was narrowed FROM (the caller's grant, the pointer caps_restore puts
	// back) and the defining scope of the command that narrowed it. They are
	// what lets a runner's act seam find the grant its runner verb's CALLER
	// held (caps_push_runner_caller_grant, RULED: BEX-1 — cx-platform-flow#12
	// (a)). Never copied by cap_current_flags: a set derived from this one is
	// a new narrowing, not this one.
	narrowed_from voidptr
	narrowed_by   voidptr
	// memo / memo_next — the [effects] narrowings made FROM this set, kept
	// so a later call of the same command under this set installs the set
	// made the first time (cx-core-code#465, caps_memo_find). Each slot
	// holds a &CapMemo published by an atomic store and never changed after.
	// Never copied: cap_current_flags starts a new CapSet.
	memo      [4]voidptr
	memo_next u32
	// narrowed_list / narrowed_live / memo_depth — on a set an [effects]
	// narrowing made: the declared list it was narrowed to, whether it was
	// made on a thread that was not revoked, and how many narrowings deep it
	// is under a set no command made (saturating). A call of a command of the
	// same scope and list under it installs it again (self recursion keeps
	// one set), and a set deeper than caps_memo_depth_max keeps no memo, so
	// one root set keeps at most 4 + 16 + 64 narrowings.
	narrowed_list []string
	narrowed_live bool
	memo_depth    u8
}

__global (
	g_active_caps voidptr
)

// ── the active set is per evaluation thread (cx-core-code#101) ──────────────
//
// `g_active_caps` is the PROCESS grant: what the command line (or a
// conformance case's [grant]) installed. Every narrowing — a `[?with-caps]`
// body, a command's `[effects]` admission, a runner's caller-grant lift — is
// the calling THREAD's: it installs the narrowed set in this thread-local
// slot, and the restore token it answers puts the slot back. Request handlers
// run concurrently on the listener's executor threads, so a process-wide
// narrowing leaked one handler's `[effects]` into every handler in flight
// (CXER0271 on a capability the process holds). A thread a body spawns
// ([?async], [?worker], [?par] workers, the task scheduler) adopts its
// spawner's set (cap_thread_carry / caps_thread_adopt), so spawning never
// sheds a narrowing; a thread that adopted nothing reads the process grant.
@[thread_local]
__global (
	g_tl_caps      voidptr
	g_tl_caps_on   bool
	g_tl_caps_cell voidptr // this thread's CapRoot in g_tl_caps_roots (registered once)
)

// caps_tl_off is the restore token of a thread whose slot was empty.
const caps_tl_off = &CapSet{}

// caps_cur answers the calling thread's active set.
@[inline]
fn caps_cur() voidptr {
	if g_tl_caps_on {
		return g_tl_caps
	}
	return g_active_caps
}

// caps_tl_token answers the restore token of the calling thread's slot.
fn caps_tl_token() voidptr {
	if g_tl_caps_on {
		return g_tl_caps
	}
	return voidptr(caps_tl_off)
}

// The collector scans no thread-local storage, so the set a thread's slot
// holds is ALSO held here, in a root cell the thread registers once, by thread
// id, for as long as the slot holds it: a narrowed set that only the slot
// referenced was collected under a running command (SIGBUS in a flow act's
// invocation). The cell is registered under the lock at the thread's first
// narrowing and dropped when the thread ends (caps_thread_unadopt); every
// narrowing and restore in between stores into the cell without the lock
// (cx-core-code#474 S4a: two lock takes and a map write a call of a def with
// [effects] before).
const g_tl_caps_roots_lock = &sync.RwMutex(sync.new_rwmutex())

@[heap]
struct CapRoot {
mut:
	set voidptr
}

__global (
	g_tl_caps_roots map[u64]&CapRoot
)

// caps_tl_cell answers the calling thread's root cell, registering it the
// first time.
fn caps_tl_cell() &CapRoot {
	if g_tl_caps_cell != unsafe { nil } {
		return unsafe { &CapRoot(g_tl_caps_cell) }
	}
	cell := &CapRoot{}
	mut l := unsafe { g_tl_caps_roots_lock }
	C.atomic_fetch_add_u64(&g_caps_roots_lock_takes, 1)
	l.lock()
	g_tl_caps_roots[cap_thread_id()] = cell
	l.unlock()
	g_tl_caps_cell = voidptr(cell)
	return cell
}

// caps_tl_cell_store keeps `c` in the calling thread's root cell.
fn caps_tl_cell_store(mut cell CapRoot, c voidptr) {
	unsafe {
		slot := voidptr(&cell.set)
		// the collector's store barrier, before and after, as caps_memo_put:
		// the cell may be an old span and the set a young object
		$if vgc_concurrent ? {
			vgc_wb_store(slot)
		}
		C.atomic_store_ptr(slot, c)
		$if vgc_concurrent ? {
			vgc_wb_store(slot)
		}
	}
}

// caps_tl_set installs `c` as the calling thread's active set.
fn caps_tl_set(c voidptr) {
	mut cell := caps_tl_cell()
	caps_tl_cell_store(mut cell, c)
	g_tl_caps = c
	g_tl_caps_on = true
}

// caps_tl_restore puts the calling thread's slot back to a token.
fn caps_tl_restore(token voidptr) {
	if token == voidptr(caps_tl_off) {
		if g_tl_caps_on && g_tl_caps_cell != unsafe { nil } {
			mut cell := unsafe { &CapRoot(g_tl_caps_cell) }
			caps_tl_cell_store(mut cell, unsafe { nil })
		}
		g_tl_caps = unsafe { nil }
		g_tl_caps_on = false
		return
	}
	caps_tl_set(token)
}

// caps_thread_unadopt empties the calling thread's slot as the thread ends (a
// spawned thread's defer, after caps_thread_adopt) and drops its root cell.
pub fn caps_thread_unadopt() {
	caps_tl_restore(voidptr(caps_tl_off))
	if g_tl_caps_cell != unsafe { nil } {
		mut l := unsafe { g_tl_caps_roots_lock }
		C.atomic_fetch_add_u64(&g_caps_roots_lock_takes, 1)
		l.lock()
		g_tl_caps_roots.delete(cap_thread_id())
		l.unlock()
		g_tl_caps_cell = unsafe { nil }
	}
}

// CapCarry is what a spawned thread adopts from its spawner: the scoped net
// denies (cx-private#747) and the spawner's active set.
pub struct CapCarry {
pub:
	net_denies []string
	caps       voidptr
	// crun: the spawner's compiled-run guard (cx-core-code#176) — a [par]
	// worker started inside a compiled run runs no effect either
	crun i64
	// effo: the spawner's open effectful runs (cx_eff_open, Rule G of
	// https://github.com/cx-home/cx-core-code/issues/433), adopted with crun
	effo i64
	// hole, habt: the spawner's open walker holes (cx_eff_hole) and the
	// refusal counter of its one fan-out — filled by a [par] fan-out alone
	// (par_carry, https://github.com/cx-home/cx-core-code/issues/440): an
	// effect-point directive on the worker's thread refuses before it acts,
	// as on the spawner's, and the spawner's hole bails
	hole i64
	habt voidptr
	// owner: the spawner's top-level evaluation (eval_owner.v, cx-core-code#303) —
	// a handle a spawned thread opens belongs to the evaluation that spawned it
	owner u64
}

// cap_thread_carry answers the calling thread's CapCarry, for a spawn.
pub fn cap_thread_carry() CapCarry {
	return CapCarry{
		net_denies: cap_thread_net_denies()
		caps:       caps_cur()
		crun:       C.cx_crun_guard()
		effo:       C.cx_eff_open()
		owner:      eval_owner_cur()
	}
}

// caps_thread_adopt installs a spawner's CapCarry on the calling (spawned)
// thread and answers whether net denies were adopted (the caller pops them,
// as caps_thread_adopt_net_denies'); the adopted set is the thread's own.
pub fn caps_thread_adopt(carry CapCarry) bool {
	eval_owner_adopt(carry.owner)
	if carry.crun > 0 {
		C.cx_crun_set_guard(carry.crun)
		C.cx_eff_open_set(carry.effo)
	}
	if carry.hole > 0 {
		C.cx_eff_hole_set(carry.hole)
		C.cx_eff_hole_sink_set(carry.habt)
	}
	if carry.caps != g_active_caps {
		caps_tl_set(carry.caps)
	}
	return caps_thread_adopt_net_denies(carry.net_denies)
}

// caps_set_empty installs the empty (deny-all / pure-only) set — the
// spec default. Effectful operations raise CXER0271 until a grant lands.
pub fn caps_set_empty() {
	g_active_caps = unsafe { nil }
	caps_tl_restore(voidptr(caps_tl_off))
}

// caps_set_all installs a full grant (the `--allow-all` opt-out, and the
// conformance runner's grant for non-deny behavior cases). L104: the
// opt-out NORMALIZES to the explicit nine-grant set + the private-range
// policy field — there is no distinct allow-all state.
pub fn caps_set_all() {
	mut c := &CapSet{
		private_range_allowed: true
	}
	for cap in capability_names() {
		set_cap_flag(mut c, cap, true)
	}
	g_active_caps = voidptr(c)
	caps_tl_restore(voidptr(caps_tl_off))
}

// caps_set_list installs an explicit least-privilege set granting exactly
// the named capabilities (Effort B per-fixture `[grant …]`). An unknown
// name is a LOUD typed error (CXER0274, #713 — never a silent no-grant:
// a typo'd grant that silently denies makes denial fixtures false-green)
// and the active set is NOT modified. The empty list is equivalent to
// `caps_set_empty`.
pub fn caps_set_list(caps []string) ! {
	mut c := &CapSet{}
	for cap in caps {
		if cap !in capability_names() {
			return error(cap_unknown_msg(cap))
		}
		set_cap_flag(mut c, cap, true)
	}
	g_active_caps = voidptr(c)
	caps_tl_restore(voidptr(caps_tl_off))
}

// cap_unknown_msg builds the E_CAP_UNKNOWN (CXER0274) refusal, naming the
// bad token and the full accepted set (§4 actionable error).
fn cap_unknown_msg(token string) string {
	return 'E_CAP_UNKNOWN: unknown capability grant name `${token}` — accepted: ${capability_names().join(', ')}, all (cx-err:CXER0274)'
}

// caps_set_net_hosts records host:port (or host-glob) scopes for the net grant
// (security.md §6 C1 coarse scoping; net.md §4.5 host-match + override). An empty
// list = the bare `--allow-net` grant (all hosts, but the §4.5 deny-set still
// applies on dial). No-op if no set is installed or it is allow-all.
pub fn caps_set_net_hosts(hosts []string) {
	if caps_cur() == unsafe { nil } {
		return
	}
	mut c := unsafe { &CapSet(caps_cur()) }
	if c.private_range_allowed {
		// the --allow-all opt-out form ignores later scoping (callers never
		// mix them; the guard keeps the invariant if one ever does).
		return
	}
	c.net_hosts = hosts.clone()
	caps_changed()
}

// cap_net_specs returns the granted net host scopes ([] = bare grant / all hosts).
fn cap_net_specs() []string {
	if caps_cur() == unsafe { nil } {
		return []
	}
	c := unsafe { &CapSet(caps_cur()) }
	return c.net_hosts.clone()
}

// cap_net_is_all reports whether the net grant is unscoped (bare --allow-net or
// allow-all) — i.e. step-1 host match is satisfied for any candidate.
fn cap_net_is_all() bool {
	if caps_cur() == unsafe { nil } {
		return false
	}
	c := unsafe { &CapSet(caps_cur()) }
	return c.net_hosts.len == 0
}

// ── read / write PATH ROOTS (security.md §2, §6 C1 coarse v1; RULED: 1061-a) ──
//
// A root is a directory-component SUBTREE grant. `--allow-read=/data` admits
// `/data` and `/data/x` and refuses `/database`: the comparison is made on
// whole path components, never on the string, because `/database`.starts_with(
// '/data') is true and that is exactly the trap #1061 names. Several roots
// UNION; a BARE `--allow-read` records no root and stays unscoped, exactly as
// a bare `--allow-net` does.
//
// ONE canonicalizer and ONE admission function serve all three grant surfaces
// (the CLI flags, the ABI `read=PATH` spec, and the `[$caps]` value's scope
// list), so the three cannot disagree about what a root covers.
//
// Canonicalization, both sides, one form: a ROOT is made absolute against the
// process working directory when the grant is INSTALLED (so `--allow-read=.`
// is the working tree, fixed at startup, and a later `chdir` cannot widen it);
// a CANDIDATE is made absolute against the working directory at the EFFECT
// POINT. Each then has a LEXICAL form (`.` / `..` components, duplicate and
// trailing separators, as text — caps_path_lexical) and a RESOLVED form, the
// path the operating system acts on (caps_path_os): walked component by
// component, a symlink replaced by its target BEFORE a following `..` applies,
// the walk ending at the first missing component with the rest appended — so
// a file about to be CREATED under an existing directory still canonicalizes,
// and `root/link/..` is the parent of link's target (cx-core-code#49). A
// root's resolved form is taken at grant time. Comparison is byte-wise.
//
// Symlink policy — BOTH forms must be admitted: the lexically-normalized
// candidate must lie under a root AND its resolved form must lie under a root.
// A symlink OUT of the granted tree denies (the resolved half) and a symlink
// INTO the tree from outside denies too (the lexical half). That is the
// strictest of #1061's three candidate policies and it is a stated property,
// not an accident.
//
// TOCTOU position, stated: v1 checks at path-resolution time immediately
// before the open, inside the same primitive call. There is no `O_NOFOLLOW`
// descriptor discipline; a path swapped between the check and the open is
// outside what v1 defends. security.md §2 records it with its follow-up issue.

// caps_set_read_roots / caps_set_write_roots record the granted path roots for
// the read / write capability. An empty list = the bare grant (unscoped).
// No-op when no set is installed or the set is the `--allow-all` opt-out —
// the same guard `caps_set_net_hosts` carries, for the same reason.
pub fn caps_set_read_roots(roots []string) {
	if caps_cur() == unsafe { nil } {
		return
	}
	mut c := unsafe { &CapSet(caps_cur()) }
	if c.private_range_allowed {
		return
	}
	c.read_roots, c.read_roots_os = caps_roots_install(roots)
	caps_changed()
}

pub fn caps_set_write_roots(roots []string) {
	if caps_cur() == unsafe { nil } {
		return
	}
	mut c := unsafe { &CapSet(caps_cur()) }
	if c.private_range_allowed {
		return
	}
	c.write_roots, c.write_roots_os = caps_roots_install(roots)
	caps_changed()
}

// caps_roots_install makes each root ABSOLUTE against the process working
// directory AT GRANT TIME and returns it in its two forms, index for index:
// the LEXICAL form (normalized as typed) and the form the operating system
// resolves the TYPED spelling to at this moment (caps_path_os) — so
// `--allow-read=.` is the working tree, fixed at start-up, a later chdir
// cannot widen it, and a root that is a symlink keeps meaning the directory it
// named when the grant was installed even if the link is retargeted later
// (cx-core-code#49).
//
// Both forms are kept because admission compares like with like: the
// candidate's lexical form against the root's lexical form (or its resolved
// one), and the candidate's resolved form against the root's resolved form.
// Storing only the resolved root would make every root reached through a
// symlink admit nothing at all — `/tmp` is `/private/tmp` on macOS, and
// `--allow-read=/tmp` would then refuse `/tmp/x`, whose lexical form lies
// under no stored root.
//
// A root naming a path that does not exist is NOT a usage error (#1059's
// `--allow-read=/nonexistent` probe row): its resolved form is its deepest
// existing ancestor resolved plus the rest as spelled, which admits only the
// paths spelled under it — the fail-closed reading.
fn caps_roots_install(roots []string) ([]string, []string) {
	mut lex := []string{cap: roots.len}
	mut res := []string{cap: roots.len}
	for r in roots {
		t := r.trim_space()
		if t == '' {
			continue
		}
		c := caps_path_lexical(t)
		if c !in lex {
			lex << c
			res << caps_path_os(t)
		}
	}
	return lex, res
}

// caps_path_roots returns the granted roots for one capability ([] = unscoped).
fn caps_path_roots(capability string) []string {
	if caps_cur() == unsafe { nil } {
		return []
	}
	c := unsafe { &CapSet(caps_cur()) }
	return match capability {
		'read' { c.read_roots.clone() }
		'write' { c.write_roots.clone() }
		else { []string{} }
	}
}

// caps_path_roots_os returns the grant-time resolved form of each granted
// root, index for index with caps_path_roots. A set whose resolved list does
// not line up (none is built that way; the guard is for a future copy that
// forgets the field) resolves its roots now rather than admitting by a
// mismatched index.
fn caps_path_roots_os(capability string, lex []string) []string {
	if caps_cur() == unsafe { nil } {
		return []
	}
	c := unsafe { &CapSet(caps_cur()) }
	res := match capability {
		'read' { c.read_roots_os.clone() }
		'write' { c.write_roots_os.clone() }
		else { []string{} }
	}
	if res.len == lex.len {
		return res
	}
	return lex.map(caps_path_os(it))
}

// caps_path_lexical makes `p` absolute against the working directory and
// normalizes it lexically: `.` components dropped, `..` components popped,
// duplicate and trailing separators collapsed. No filesystem touch. It is the
// LEXICAL half of the judgement (a symlink INTO the tree from outside denies)
// and the spelling a refusal names; it is never the path the operating system
// acts on — caps_path_os is.
fn caps_path_lexical(p string) string {
	mut s := if p == '' { '.' } else { p }
	if !s.starts_with('/') {
		wd := os.getwd()
		s = if wd == '' { '/' + s } else { wd + '/' + s }
	}
	mut parts := []string{}
	for seg in s.split('/') {
		if seg == '' || seg == '.' {
			continue
		}
		if seg == '..' {
			if parts.len > 0 {
				parts.delete_last()
			}
			continue
		}
		parts << seg
	}
	if parts.len == 0 {
		return '/'
	}
	return '/' + parts.join('/')
}

// caps_path_max_links bounds the symlinks one resolution follows — the
// kernel's own ELOOP bound (MAXSYMLINKS is 32 on macOS, 40 on Linux; the
// larger is taken, so no path the operating system can open is refused here).
const caps_path_max_links = 40

// caps_path_unresolvable is the resolved form of a path whose walk meets more
// links than caps_path_max_links (a loop). It lies under no root but `/`, so a
// scoped grant refuses it; the operating system answers ELOOP for it anyway.
const caps_path_unresolvable = '/\x01cx-unresolvable-symlink-loop'

// caps_path_os is the path the OPERATING SYSTEM acts on (cx-core-code#49): `p`
// made absolute against the working directory, then walked component by
// component in order, exactly as path resolution walks it —
//   - a component that is a SYMLINK is replaced by its target before anything
//     after it is applied (an absolute target restarts at `/`, a relative one
//     continues from the link's directory), so `root/link/..` is the parent of
//     link's TARGET, never `root`; a DANGLING link is followed too, because a
//     create through it creates its target;
//   - `..` from a resolved directory is its physical parent;
//   - the first component that does not exist ends the filesystem walk: it and
//     everything after it are appended as spelled (a `..` among them pops the
//     spelled part), so a path about to be CREATED under an existing directory
//     still canonicalizes;
//   - the existing, link-free prefix is finally passed through `os.real_path`
//     for its on-disk spelling (security.md §2's case/Unicode limitation).
// Folding `..` lexically BEFORE resolving — the form this replaced — judged
// `root/link/../w.txt` as `root/w.txt` while the write landed in link's
// target's parent.
fn caps_path_os(p string) string {
	mut s := if p == '' { '.' } else { p }
	if !s.starts_with('/') {
		wd := os.getwd()
		s = if wd == '' { '/' + s } else { wd + '/' + s }
	}
	// todo is a stack: the next component is its LAST element.
	mut todo := s.split('/').reverse()
	mut cur := []string{} // the resolved, existing, link-free prefix
	mut tail := []string{} // the components from the first missing one on
	mut links := 0
	for todo.len > 0 {
		seg := todo.pop()
		if seg == '' || seg == '.' {
			continue
		}
		if seg == '..' {
			if tail.len > 0 {
				tail.delete_last()
			} else if cur.len > 0 {
				cur.delete_last()
			}
			continue
		}
		if tail.len > 0 {
			tail << seg
			continue
		}
		cand := '/' + (cur.join('/') + '/' + seg).trim_left('/')
		if os.is_link(cand) {
			links++
			if links > caps_path_max_links {
				return caps_path_unresolvable
			}
			target := os.readlink(cand) or { return caps_path_unresolvable }
			if target.starts_with('/') {
				cur.clear()
			}
			for t in target.split('/').reverse() {
				todo << t
			}
			continue
		}
		if os.exists(cand) {
			cur << seg
		} else {
			tail << seg
		}
	}
	mut base := '/' + cur.join('/')
	if cur.len > 0 {
		rp := os.real_path(base)
		if rp != '' {
			base = rp
		}
	}
	if tail.len == 0 {
		return base
	}
	return caps_path_lexical(base + '/' + tail.join('/'))
}

// caps_path_under reports whether `cand` IS `root` or lies under it by whole
// directory components. Both arguments are canonical forms.
fn caps_path_under(root string, cand string) bool {
	if root == '/' {
		return true
	}
	if cand == root {
		return true
	}
	return cand.starts_with(root + '/')
}

// caps_path_allowed is THE admission function: it answers whether `path` is
// inside the roots granted for `capability`. An unscoped grant (no roots)
// admits everything — the boolean gate is the whole test, as it was before
// scoping existed. A scoped grant admits only when BOTH the lexical form of
// the candidate and the form the operating system resolves it to
// (caps_path_os) lie under some root. Every read / write effect point that
// names a path reaches it — caps_path_guard, cap_guard_path and
// cap_read_denial_message are its three carriers — so the judgement lives in
// ONE place, never per verb (cx-core-code#49).
//
// It does NOT check the boolean grant: the effect point charges that first
// through `cap_guard`, so a denial says "no capability" before it says
// "outside the root".
pub fn caps_path_allowed(capability string, path string) bool {
	roots := caps_path_roots(capability)
	if roots.len == 0 {
		return true
	}
	roots_os := caps_path_roots_os(capability, roots)
	lex := caps_path_lexical(path)
	res := caps_path_os(path)
	mut lex_ok := false
	mut res_ok := false
	for i, r in roots {
		// A root is judged in BOTH its spellings — as typed (made absolute
		// and normalized) and as the operating system resolved it at grant
		// time — because they name one granted directory and the two halves
		// of the candidate arrive in different spellings: a RELATIVE candidate
		// is joined to the working directory, which the operating system
		// already hands back resolved (`/tmp` is `/private/tmp` on macOS),
		// while an ABSOLUTE one arrives as typed. Admitting the lexical
		// candidate under either root spelling costs nothing — both name the
		// same subtree the caller granted — and keeps the symlink property: a
		// symlink OUT of the granted tree (and a link followed by `..`) still
		// fails the resolved test below, and a symlink INTO the tree from
		// outside still lies under neither spelling of the root.
		rr := roots_os[i]
		if caps_path_under(r, lex) || caps_path_under(rr, lex) {
			lex_ok = true
		}
		if caps_path_under(rr, res) {
			res_ok = true
		}
	}
	return lex_ok && res_ok
}

// caps_path_named is how a refusal names the judged path: its canonical
// (lexical) spelling, and — when the operating system resolves it elsewhere
// (a symlink on the way) — where it resolves, so `root/link/../w.txt` is not
// reported as the in-root `root/w.txt` it is not.
fn caps_path_named(path string) string {
	canon := caps_path_lexical(path)
	res := caps_path_os(path)
	if res == canon {
		return canon
	}
	if res == caps_path_unresolvable {
		return '${canon} (a symlink loop: it resolves nowhere)'
	}
	return '${canon} (it resolves to ${res})'
}

// cap_path_deny builds the CXER0271 refusal for a path outside the roots.
// §4 actionable error, in CXF-3's form/position/fix shape: it names the
// capability, the requested path in CANONICAL form (the caller typed a
// relative or `..`-bearing spelling; the boundary judged this one) with where
// it resolves when a symlink moves it, the roots in force, and the fix.
fn cap_path_deny(capability string, path string) cx.Node {
	roots := caps_path_roots(capability)
	canon := caps_path_lexical(path)
	word := if roots.len == 1 { 'root' } else { 'roots' }
	mut dir := os.dir(canon)
	if dir == '' {
		dir = '/'
	}
	return mk_err(cap_denied_code, 'E_CAP_DENIED: ${capability} denied: ${caps_path_named(path)} is outside the granted ${word} ${roots.join(', ')} — add --allow-${capability}=${dir} or run without the scope')
}

// caps_path_guard returns the scope denial for one candidate path, or none.
// Effect points that have already charged the boolean gate call:
//   if d := caps_path_guard('read', path) { return d }
pub fn caps_path_guard(capability string, path string) ?cx.Node {
	if path == '' {
		return none
	}
	if caps_path_allowed(capability, path) {
		return none
	}
	return cap_path_deny(capability, path)
}

// caps_path_guard_nofollow is caps_path_guard for a verb that acts on the path
// AS a link (unlink, rename, lstat, readlink, the name a symlink creates): the
// operating system lands on the final component itself, so the judged path is
// the RESOLVED parent directory joined with the final name — an in-root link
// that points out of the root is removed, renamed or read as a link, while a
// link on the way to it (a parent that leaves the root) still refuses
// (cx-core-code#55). A final component of `.` or `..` names a directory the
// OS reaches through the path, so it is judged as caps_path_guard judges it.
pub fn caps_path_guard_nofollow(capability string, path string) ?cx.Node {
	if path == '' {
		return none
	}
	if caps_path_allowed_nofollow(capability, path) {
		return none
	}
	return cap_path_deny(capability, path)
}

fn caps_path_allowed_nofollow(capability string, path string) bool {
	roots := caps_path_roots(capability)
	if roots.len == 0 {
		return true
	}
	trimmed := path.trim_right('/')
	base := os.base(trimmed)
	if trimmed == '' || base == '.' || base == '..' || base == '' {
		return caps_path_allowed(capability, path)
	}
	parent := os.dir(trimmed)
	roots_os := caps_path_roots_os(capability, roots)
	lex := caps_path_lexical(trimmed)
	pres := caps_path_os(if parent == '' { '.' } else { parent })
	if pres == caps_path_unresolvable {
		return false
	}
	res := if pres == '/' { '/' + base } else { pres + '/' + base }
	mut lex_ok := false
	mut res_ok := false
	for i, r in roots {
		rr := roots_os[i]
		if caps_path_under(r, lex) || caps_path_under(rr, lex) {
			lex_ok = true
		}
		if caps_path_under(rr, res) {
			res_ok = true
		}
	}
	return lex_ok && res_ok
}

// cap_read_denial_message is the same judgement as `cap_guard_path('read', …)`
// for the one effect point that carries an error STRING rather than an err
// VALUE: path-form `[?lib]` resolution, whose resolver returns `!&Module`
// (#1539). It answers the E_CAP_DENIED text when the read is refused and
// `none` when it may proceed, recording the admitted effect on the witness
// trace exactly as `cap_guard` does — one judgement, two carriers.
pub fn cap_read_denial_message(path string, what string) ?string {
	if !cap_allowed('read') {
		return 'E_CAP_DENIED: read capability required for ${what}; none granted (grant via --allow-read)'
	}
	if caps_path_allowed('read', path) {
		effects_trace_record('read', what)
		return none
	}
	roots := caps_path_roots('read')
	canon := caps_path_lexical(path)
	word := if roots.len == 1 { 'root' } else { 'roots' }
	mut dir := os.dir(canon)
	if dir == '' {
		dir = '/'
	}
	return 'E_CAP_DENIED: read denied: ${caps_path_named(path)} is outside the granted ${word} ${roots.join(', ')} — add --allow-read=${dir} or run without the scope'
}

// cap_guard_path is `cap_guard` plus the path admission — the boolean gate
// first (so an ungranted capability says so), then the root check.
pub fn cap_guard_path(capability string, path string, resource string) ?cx.Node {
	if d := cap_guard(capability, resource) {
		return d
	}
	return caps_path_guard(capability, path)
}

// cap_private_range_allowed reports whether the §4.5 private-range deny set is
// bypassed — the L104 policy field, set ONLY by the --allow-all opt-out and
// distinct from a merely unscoped net grant (bare --allow-net keeps the deny
// set: it is the secure default for any net grant absent a literal-IP scope —
// #47). Formerly `cap_allow_all` (the retired distinct allow-all state).
fn cap_private_range_allowed() bool {
	if caps_cur() == unsafe { nil } {
		return false
	}
	c := unsafe { &CapSet(caps_cur()) }
	return c.private_range_allowed
}

// caps_apply_spec installs the capability set described by a host grant
// spec string (the ABI `cx_code_eval_caps` `caps` arg / the CLI's combined
// `--allow-*` set). Deny-by-default: '' ⇒ empty (pure-only); 'all' / '*' ⇒
// full grant; otherwise a comma/space/tab-separated capability list.
// `cap=resource` is THE scope spelling (L114/#713: the former `cap:resource`
// token is GONE — `cap:` is the reserved capability-value address prefix,
// governance §12.3; one spelling, one meaning — a token containing `:` is
// refused, cutover-first, no dual-accept). An unknown capability name is a
// LOUD typed error (CXER0274). On any refusal the active set is NOT
// modified.
pub fn caps_apply_spec(spec string) ! {
	g := caps_spec_parse(spec)!
	if g.empty {
		caps_set_empty()
		return
	}
	if g.all {
		caps_set_all()
		return
	}
	caps_set_list(g.caps)!
	if g.net_hosts.len > 0 {
		caps_set_net_hosts(g.net_hosts)
	}
	if g.read_roots.len > 0 {
		caps_set_read_roots(g.read_roots)
	}
	if g.write_roots.len > 0 {
		caps_set_write_roots(g.write_roots)
	}
}

// CapSpec is a host grant spec, parsed: `empty` ('' — deny-by-default), `all`
// ('all' / '*'), else the capability names with the scopes `net=`, `read=`
// and `write=` recorded (no scope = unscoped).
pub struct CapSpec {
pub:
	empty       bool
	all         bool
	caps        []string
	net_hosts   []string
	read_roots  []string
	write_roots []string
}

// caps_spec_parse reads a host grant spec with every refusal caps_apply_spec
// makes, and installs nothing — so a spec can be judged (a corpus ceiling,
// cx-private#734) by the one parser that admits it.
pub fn caps_spec_parse(spec string) !CapSpec {
	s := spec.trim_space()
	if s == '' {
		return CapSpec{
			empty: true
		}
	}
	if s == 'all' || s == '*' {
		return CapSpec{
			all: true
		}
	}
	mut caps := []string{}
	mut net_hosts := []string{}
	mut read_roots := []string{}
	mut write_roots := []string{}
	for tok in s.split_any(' \t,') {
		t := tok.trim_space()
		if t == '' {
			continue
		}
		if t.contains(':') && !t.all_before(':').contains('=') {
			// a `:` before any `=` is the retired `cap:resource` spelling —
			// it collides with the `cap:` address prefix (L114). Refuse and
			// name the one spelling.
			return error('E_CAP_UNKNOWN: grant token `${t}` uses the retired `:` scope spelling — scope with `cap=resource` (e.g. `net=${t.all_after(':')}`); the `cap:` spelling is reserved for capability-value addresses (L114) (cx-err:CXER0274)')
		}
		// split a `cap=resource` scope suffix → bare cap + scope.
		cap_name := t.all_before('=')
		if cap_name !in capability_names() {
			return error(cap_unknown_msg(cap_name))
		}
		// #1059's fail-open, on the ABI grant surface (the CLI's parse sites
		// carry the same refusal). `net`, `read` and `write` ENFORCE their
		// scope; every OTHER capability's suffix would be IGNORED and would
		// install BLANKET authority, so it refuses instead — the caller asked
		// for narrower and would have received wider, with nothing to say so
		// (RULED: 1061-a (6): the accept-and-ignore of `env=HOME` ends here;
		// real per-name / per-executable scoping stays unruled).
		if t.contains('=') && cap_name !in ['read', 'write', 'net'] {
			return error('E_CAP_SCOPE_UNENFORCED: grant token `${t}` — ${cap_name} scoping is NOT IMPLEMENTED; the resource would be IGNORED and the grant would be BLANKET ${cap_name} authority, not the narrowing this spells. Grant the bare `${cap_name}` explicitly; `read=PATH`, `write=PATH` and `net=host[:port]` are the scopes enforced today (cx-home/cx-private#1061) (cx-err:CXER0274)')
		}
		caps << cap_name
		// A `net=<host>[:<port>]` token additionally records a host scope, so
		// the net grant is least-privilege (only the named host is dialable)
		// AND a literal-IP / `localhost` scope overrides the §4.5
		// private-range deny set (net.md §4.5; #47). A bare `net` stays
		// unscoped (all hosts; the deny set still applies on dial).
		if cap_name == 'net' && t.contains('=') {
			scope := t.all_after('=').trim_space()
			if scope != '' {
				net_hosts << scope
			}
		}
		// `read=PATH` / `write=PATH` record a path ROOT (RULED: 1061-a).
		// Several tokens UNION; a bare `read` records none and stays
		// unscoped, exactly as a bare `net` does.
		if cap_name in ['read', 'write'] && t.contains('=') {
			scope := t.all_after('=').trim_space()
			if scope == '' {
				return error('E_CAP_SCOPE_EMPTY: grant token `${t}` names an EMPTY ${cap_name} root — write the directory the grant covers (`${cap_name}=/path`), or grant the bare `${cap_name}` for the whole filesystem (cx-err:CXER0274)')
			}
			if cap_name == 'read' {
				read_roots << scope
			} else {
				write_roots << scope
			}
		}
	}
	return CapSpec{
		caps:        caps
		net_hosts:   net_hosts
		read_roots:  read_roots
		write_roots: write_roots
	}
}

// caps_spec_within_ceiling narrows a grant spec to a CEILING (cx-private#734:
// `cx corpus --ceiling=SPEC`, the hermetic executor's bound on what any case
// of a corpus may be granted). The answer is the spec of the intersection: a
// capability the ceiling lacks is dropped; a scoped `read` / `write` keeps the
// roots that lie inside both (the deeper of two nested roots — a case root
// under a ceiling root, or a ceiling root under an unscoped or wider case
// grant), and drops the capability when none does; a `net` keeps the hosts
// both name, the ceiling's hosts when the case's grant is unscoped, and drops
// it when they share none. 'all' meets the ceiling as every capability
// unscoped. The case then runs under the narrowed set, so an effect past the
// ceiling is the effect point's own CXER0271 — never a silent widening and
// never a skipped case.
pub fn caps_spec_within_ceiling(spec string, ceiling string) !string {
	// 'none' is the corpus spelling of the EMPTY set (PYE-3), on either side.
	g := caps_spec_parse(if spec.trim_space() == 'none' { '' } else { spec })!
	c := caps_spec_parse(if ceiling.trim_space() == 'none' { '' } else { ceiling })!
	if c.all || g.empty {
		return if g.empty { '' } else { spec.trim_space() }
	}
	if c.empty {
		return ''
	}
	gcaps := if g.all { capability_names() } else { g.caps }
	mut out := []string{}
	for name in capability_names() {
		if name !in gcaps || name !in c.caps {
			continue
		}
		if name in ['read', 'write'] {
			groots := if name == 'read' { g.read_roots } else { g.write_roots }
			croots := if name == 'read' { c.read_roots } else { c.write_roots }
			if croots.len == 0 && groots.len == 0 {
				out << name
				continue
			}
			mut kept := []string{}
			if croots.len == 0 {
				kept << groots
			} else if groots.len == 0 {
				kept << croots
			} else {
				for r in groots {
					rl := caps_path_lexical(r)
					for cr in croots {
						cl := caps_path_lexical(cr)
						if caps_path_under(cl, rl) && rl !in kept {
							kept << rl
						} else if caps_path_under(rl, cl) && cl !in kept {
							kept << cl
						}
					}
				}
			}
			for r in kept {
				out << '${name}=${r}'
			}
			continue
		}
		if name == 'net' {
			if c.net_hosts.len == 0 && g.net_hosts.len == 0 {
				out << name
				continue
			}
			mut kept := []string{}
			if c.net_hosts.len == 0 {
				kept << g.net_hosts
			} else if g.net_hosts.len == 0 {
				kept << c.net_hosts
			} else {
				for h in g.net_hosts {
					if h in c.net_hosts && h !in kept {
						kept << h
					}
				}
			}
			for h in kept {
				out << 'net=${h}'
			}
			continue
		}
		out << name
	}
	return out.join(' ')
}

// caps_snapshot / caps_restore support `[?with-caps]` narrowing: snapshot
// the active set, install a narrowed copy for the body, restore after.
fn caps_snapshot() voidptr {
	return caps_tl_token()
}

fn caps_restore(saved voidptr) {
	caps_tl_restore(saved)
}

// ── §10.5.7.2 cancellation-revokes-capabilities (thread-scoped, #541) ────────
//
// Once a task is cancelled its capability set narrows to EMPTY for the
// remainder of the task. The lazy substrate narrowed the global set around
// the (single-threaded) drive; with eager spawned futures the narrowing
// must be per-thread: the future's thread id registers here when its
// cancel flag is raised, and cap_allowed denies everything on a revoked
// thread. The registry entry clears when the thread publishes its
// terminal state (run_future_thread's defer). Cancellation POINTS still
// observe the flag FIRST and report CXER0260 — the §10.5.7.2 precedence
// is theirs; this is the backstop for raw effects reached between points.
const g_revoked_tids_lock = &sync.RwMutex(sync.new_rwmutex())

__global (
	g_revoked_tids map[u64]bool
	// g_revoked_n: the registry's size, written under its lock and read without it,
	// so a capability check on a run with no revoked thread takes no lock
	// (cx-private#1923: k workers checking per row queued at the read lock)
	g_revoked_n u64
	// g_revoked_locked: the checks that took the registry's read lock (a test's count)
	g_revoked_locked u64
)

pub fn cap_thread_id() u64 {
	return u64(C.pthread_self())
}

pub fn caps_revoke_thread(tid u64) {
	mut l := unsafe { g_revoked_tids_lock }
	l.lock()
	defer { l.unlock() }
	g_revoked_tids[tid] = true
	C.atomic_store_u64(&g_revoked_n, u64(g_revoked_tids.len))
}

pub fn caps_unrevoke_thread(tid u64) {
	mut l := unsafe { g_revoked_tids_lock }
	l.lock()
	defer { l.unlock() }
	g_revoked_tids.delete(tid)
	C.atomic_store_u64(&g_revoked_n, u64(g_revoked_tids.len))
}

// caps_revoke_future_thread revokes a cancelled future's thread only while its
// body still runs. The body's exit (caps_unrevoke_future_thread) clears the
// stamped id under this registry's lock, so a cancel that reaches a finished
// future — [?with-open] closing an awaited [?async] — revokes nothing. It had
// revoked the finished body's pthread id for good, and the next body on a
// thread with that id (a [par] worker, a later future) was denied every
// capability (cancel_revoke_done_test.v).
pub fn caps_revoke_future_thread(mut fut FutureRecord) {
	mut l := unsafe { g_revoked_tids_lock }
	l.lock()
	defer { l.unlock() }
	if fut.thread_id == 0 {
		return
	}
	g_revoked_tids[fut.thread_id] = true
	C.atomic_store_u64(&g_revoked_n, u64(g_revoked_tids.len))
}

// caps_unrevoke_future_thread is the body's exit: its thread leaves the
// registry and the future forgets the id, both under the lock a cancel takes.
pub fn caps_unrevoke_future_thread(mut fut FutureRecord) {
	mut l := unsafe { g_revoked_tids_lock }
	l.lock()
	defer { l.unlock() }
	g_revoked_tids.delete(fut.thread_id)
	fut.thread_id = 0
	C.atomic_store_u64(&g_revoked_n, u64(g_revoked_tids.len))
}

fn cap_thread_revoked() bool {
	if C.atomic_load_u64(&g_revoked_n) == 0 {
		return false
	}
	mut l := unsafe { g_revoked_tids_lock }
	l.rlock()
	defer { l.runlock() }
	C.atomic_fetch_add_u64(&g_revoked_locked, 1)
	if g_revoked_tids.len == 0 {
		return false
	}
	return cap_thread_id() in g_revoked_tids
}

// cap_revoked_locked_reads answers how many checks took the registry's lock.
fn cap_revoked_locked_reads() u64 {
	return C.atomic_load_u64(&g_revoked_locked)
}

// cap_allowed reports whether `capability` is granted by the active set.
// nil set (empty/default) denies everything.
fn cap_allowed(capability string) bool {
	if cap_thread_revoked() {
		return false // §10.5.7.2 — cancelled task, capability set is EMPTY
	}
	if caps_cur() == unsafe { nil } {
		return false
	}
	c := unsafe { &CapSet(caps_cur()) }
	return match capability {
		'read' { c.read }
		'write' { c.write }
		'net' { c.net }
		'env' { c.env }
		'clock' { c.clock }
		'random' { c.random }
		'subprocess' { c.subprocess }
		'eval' { c.eval }
		'secret-reveal' { c.secret_reveal }
		'keychain' { c.keychain }
		'ffi' { c.ffi }
		else { false }
	}
}

// cap_deny builds the spec E_CAP_DENIED (CXER0271) err VALUE, naming the
// missing capability + the requested resource (§4 actionable error).
fn cap_deny(capability string, resource string) cx.Node {
	return mk_err(cap_denied_code, 'E_CAP_DENIED: ${capability} capability required for ${resource}; none granted (grant via --allow-${capability})')
}

// cap_guard returns the denial err VALUE when `capability` is not granted,
// or none when the effect may proceed. Effect points call:
//   if d := cap_guard('env', name) { return d }
pub fn cap_guard(capability string, resource string) ?cx.Node {
	// cx-core-code#176: no effect acts inside a compiled run that may bail
	// to the walker (the run bails; its walker re-run is the one that acts)
	if crun_effect_refused() {
		return mk_err('cx-err:CXER0271', 'E_CAP_DENIED: ${capability} effect deferred to the walker (a compiled run, cx-core-code#176)')
	}
	if cap_allowed(capability) {
		// The one choke point every §2.1 effect point crosses: an
		// ADMITTED effect records on the out-effects witness trace
		// (stream 22 W1 — order and count become corpus-checkable).
		effects_trace_record(capability, resource)
		return none
	}
	return cap_deny(capability, resource)
}

// cap_current_flags materialises the active set as an explicit-boolean
// CapSet value — expanding the two implicit forms (nil = empty/deny-all,
// allow_all = grant-all) into concrete per-capability bools. This is the
// basis for `[?with-caps]` narrowing: we need a concrete set to clear
// individual capabilities from, even when the inherited set is implicit.
fn cap_current_flags() CapSet {
	caps := ['read', 'write', 'net', 'env', 'clock', 'random', 'subprocess',
		'eval', 'secret-reveal', 'keychain', 'ffi']
	mut c := CapSet{}
	for cap in caps {
		set_cap_flag(mut c, cap, cap_allowed(cap))
	}
	// Preserve carried scopes from the current explicit set (if any) so a
	// narrowing that does not touch a scoped capability keeps its scope.
	if caps_cur() != unsafe { nil } {
		cur := unsafe { &CapSet(caps_cur()) }
		c.private_range_allowed = cur.private_range_allowed
		c.read_roots = cur.read_roots.clone()
		c.write_roots = cur.write_roots.clone()
		c.read_roots_os = cur.read_roots_os.clone()
		c.write_roots_os = cur.write_roots_os.clone()
		c.net_hosts = cur.net_hosts.clone()
		// scoped denies ACCUMULATE across nested [?with-caps] (#1332): the
		// narrowing is deny-only, so an inner set can add a deny but never
		// drop one the enclosing set installed.
		c.net_denied = cur.net_denied.clone()
		c.env_names = cur.env_names.clone()
		c.exec_allow = cur.exec_allow.clone()
	}
	return c
}

// set_cap_flag sets one capability bool on a CapSet by name.
// capability_names returns every capability name the grant surface accepts
// (`--allow-<name>` on the CLI, `[grant ...]` in fixtures). The CLI help is
// generated from THIS list (vcx/cmd/main.v usage_text, #417) so the
// documented set cannot drift from the accepted set — keep it in lockstep
// with the set_cap_flag match below (same names, same order as the CapSet
// fields).
pub fn capability_names() []string {
	return ['read', 'write', 'net', 'env', 'clock', 'random', 'subprocess', 'eval', 'secret-reveal',
		'keychain', 'ffi']
}

// common_capability_names is `capability_names()` MINUS `secret-reveal` —
// the grant set behind `--allow-common` (RULED 833-1a).
//
// It exists because there was no broad grant a guide could recommend.
// Capabilities are deny-by-default, so any effectful script needs grants,
// and the one broad grant CX shipped was `--allow-all` — which includes
// `secret-reveal`, the capability that DECLASSIFIES a secret value
// (security.md §45, cxdm.md §12). A getting-started page cannot hand a
// newcomer the flag that also turns off secret protection, so the docs were
// left enumerating capabilities per example.
//
// This is a grant-set convenience and nothing more: no new capability, no
// change to the capability model, no evaluation / identity / canonical-form
// consequence. In particular `--allow-all` keeps its exact behaviour — it
// is load-bearing for the concurrency soundness gate (which starts servers
// with it) and the release path (which publishes the registry with it), and
// five test files assert on its exact combined stdout+stderr.
//
// The name says what the set IS — the common working set — rather than
// claiming "safe" or "dev-only", neither of which it guarantees: everything
// in it is still an effect, and a script granted `write` + `net` can still
// do real damage. What it guarantees is narrower and checkable: a secret
// stays sealed.
//
// `keychain` (security.md §2; cx-platform-secrets#2) stays out of the set for
// the same reason: it reads credentials out of the OS keychain as plain
// text, so a broad grant that promises "a secret stays sealed" cannot carry
// it. A program that reads the keychain names `--allow-keychain`.
pub fn common_capability_names() []string {
	// `ffi` (cx-core-code#185) is out for a third reason: native code runs
	// with the process's whole authority, outside every other capability.
	return capability_names().filter(it != 'secret-reveal' && it != 'keychain' && it != 'ffi')
}

// caps_set_common installs the `--allow-common` set: every capability in
// the common working set, and NOT `secret-reveal` — so a declassification
// under this grant refuses with CXER0271 exactly as it does under an
// explicit least-privilege set.
//
// `private_range_allowed` stays FALSE. That field is `--allow-all`'s one
// behaviour beyond the explicit full grant set (L104), and the rule on it is
// "never set by an explicit grant list; cleared by any narrowing" —
// `--allow-common` is a narrowing. So `--allow-all` remains strictly wider
// than every other grant in exactly the way the capabilities guide already
// documents, and a broad grant we are about to RECOMMEND does not quietly
// open the §4.5 private-range deny set. A local-service example asks for the
// scope it needs (`--allow-net=127.0.0.1:PORT`), which is the narrower and
// more honest thing for a tutorial to teach anyway.
pub fn caps_set_common() {
	mut c := &CapSet{}
	for cap in common_capability_names() {
		set_cap_flag(mut c, cap, true)
	}
	g_active_caps = voidptr(c)
	caps_tl_restore(voidptr(caps_tl_off))
}

fn set_cap_flag(mut c CapSet, capability string, val bool) {
	match capability {
		'read' { c.read = val }
		'write' { c.write = val }
		'net' { c.net = val }
		'env' { c.env = val }
		'clock' { c.clock = val }
		'random' { c.random = val }
		'subprocess' { c.subprocess = val }
		'eval' { c.eval = val }
		'secret-reveal' { c.secret_reveal = val }
		'keychain' { c.keychain = val }
		'ffi' { c.ffi = val }
		else {}
	}
}

// g_caps_narrow_builds counts the narrowed sets caps_push_effects_narrowed
// builds (cx-core-code#465: a test reads that a loop builds one).
// g_caps_gen is the generation of every installed set's CONTENTS: a set
// changed in place (caps_set_net_hosts / caps_set_read_roots /
// caps_set_write_roots) bumps it, and a kept narrowing of an older generation
// is never installed again.
__global (
	g_caps_narrow_builds    u64
	g_caps_gen              u64
	g_caps_roots_lock_takes u64 // takes of g_tl_caps_roots_lock (cx-core-code#474 S4a reads it)
)

// caps_memo_depth_max: a set this many narrowings deep keeps no memo (a root
// set keeps at most 4 + 4^2 + 4^3 = 84 narrowings, each with its declared
// list and the defining scope it names).
const caps_memo_depth_max = u8(3)

fn C.atomic_load_ptr(voidptr) voidptr
fn C.atomic_store_ptr(voidptr, voidptr)
fn C.atomic_fetch_add_u32(voidptr, u32) u32

// caps_changed marks every kept narrowing stale: a set was changed in place.
fn caps_changed() {
	C.atomic_fetch_add_u64(&g_caps_gen, 1)
}

// CapMemo is one kept [effects] narrowing (cx-core-code#465): the set made by
// narrowing its holder to `allowed` for a command of defining scope `owner`,
// while g_caps_gen was `gen`. Immutable once published.
@[heap]
struct CapMemo {
	allowed []string
	owner   voidptr
	gen     u64
	set     voidptr
}

// caps_same_list reports whether two declared lists name the same
// capabilities in the same order (a def's list is one array for every call).
@[inline]
fn caps_same_list(a []string, b []string) bool {
	if a.len != b.len {
		return false
	}
	if a.len == 0 || a.data == b.data {
		return true
	}
	for j, x in a {
		if b[j] != x {
			return false
		}
	}
	return true
}

// caps_memo_find answers the kept narrowing of `prev` for (allowed, owner,
// gen), or nil. Keyed on the caller's set by WHERE it is kept, not by its
// address: the memo lives on that set, so a set freed and its address used
// again starts with no memo; and the kept set holds the caller
// (narrowed_from) and the owner (narrowed_by), so neither is collected while
// the memo names it.
fn caps_memo_find(prev voidptr, allowed []string, owner voidptr, gen u64) voidptr {
	p := unsafe { &CapSet(prev) }
	for i in 0 .. 4 {
		mp := C.atomic_load_ptr(unsafe { voidptr(&p.memo[i]) })
		if mp == unsafe { nil } {
			continue
		}
		m := unsafe { &CapMemo(mp) }
		if m.owner == owner && m.gen == gen && caps_same_list(m.allowed, allowed) {
			return m.set
		}
	}
	return unsafe { nil }
}

// caps_memo_put keeps `nc` on `prev` in the next of its four slots (a caller
// that calls more than four commands in turn reuses the oldest slot).
fn caps_memo_put(prev voidptr, allowed []string, owner voidptr, gen u64, nc voidptr) {
	mut p := unsafe { &CapSet(prev) }
	m := &CapMemo{
		allowed: allowed
		owner:   owner
		gen:     gen
		set:     nc
	}
	i := C.atomic_fetch_add_u32(&p.memo_next, 1) % 4
	unsafe {
		slot := voidptr(&p.memo[i])
		// the collector's store barrier, before and after, as every atomic
		// pointer store into a heap object here (builtin_route.v rhit): `prev`
		// may be a permanent or an old span, and the memo a young object
		$if vgc_concurrent ? {
			vgc_wb_store(slot)
		}
		C.atomic_store_ptr(slot, voidptr(m))
		$if vgc_concurrent ? {
			vgc_wb_store(slot)
		}
	}
}

// caps_push_effects_narrowed installs a KEEP-ONLY narrowed copy of the
// active set for a command body's dynamic extent (code.md §12.2.7,
// stream 6 L110): every capability NOT in the def's declared
// `[effects …]` set is cleared, so the body runs under
// (caller's grant ∩ declared set). Strictly a narrowing — a declared
// capability the caller did NOT grant stays denied (cap_current_flags
// materializes only granted caps). The private-range policy field
// clears (interior set, the L104 rule). Returns the prior pointer for
// caps_restore, exactly like caps_push_narrowed.
//
// The narrowed set depends only on the caller's set (its contents at
// generation g_caps_gen), the declared list and the defining scope, so it is
// made once and kept on the caller's set (cx-core-code#465: 13 allocations,
// ~1.3 KB a call before). A revoked thread neither reads nor keeps one (its
// narrowing is empty while revoked), and a nil caller set (deny-all) keeps
// nothing.
//
// What stays kept is bounded by construction (the keeper's read,
// cx-core-code#465 issuecomment-7787867266): a command called under a set
// that is already its own scope's narrowing to the same list (self recursion,
// or a command calling another of its module with the same list) installs
// that set again — narrowing a narrowed set to the same list changes nothing,
// and caps_push_runner_caller_grant walks past consecutive sets of one owner
// to the same caller either way — so a recursion keeps one set at any depth;
// and a set caps_memo_depth_max narrowings deep keeps no memo, so a root set
// keeps at most 84, each holding the defining scope it was made for (a def
// made per iteration: the last four scopes a caller's set narrowed for).
fn caps_push_effects_narrowed(allowed []string, owner voidptr) voidptr {
	saved := caps_tl_token()
	prev := caps_cur()
	live := !cap_thread_revoked()
	mut depth := u8(1)
	if prev != unsafe { nil } {
		p := unsafe { &CapSet(prev) }
		if live && p.narrowed_live && p.narrowed_by == owner
			&& caps_same_list(p.narrowed_list, allowed) {
			caps_tl_set(prev)
			return saved
		}
		if p.memo_depth < 255 {
			depth = p.memo_depth + 1
		} else {
			depth = 255
		}
	}
	keep := prev != unsafe { nil } && live && depth <= caps_memo_depth_max
	gen := C.atomic_load_u64(&g_caps_gen)
	if keep {
		kept := caps_memo_find(prev, allowed, owner, gen)
		if kept != unsafe { nil } {
			caps_tl_set(kept)
			return saved
		}
	}
	C.atomic_fetch_add_u64(&g_caps_narrow_builds, 1)
	mut c := cap_current_flags()
	c.private_range_allowed = false
	for cap in capability_names() {
		if cap !in allowed {
			set_cap_flag(mut c, cap, false)
		}
	}
	// a kept set holds its own copy of the list (its memo shares it); one
	// that is not kept names the def's own array, which nothing writes
	list := if keep { allowed.clone() } else { allowed }
	nc := &CapSet{
		...c
		narrowed_from: prev
		narrowed_by:   owner
		narrowed_list: list
		narrowed_live: live
		memo_depth:    depth
	}
	if keep {
		caps_memo_put(prev, list, owner, gen, voidptr(nc))
	}
	caps_tl_set(voidptr(nc))
	return saved
}

// caps_push_runner_caller_grant installs, for an act's invocation, the grant
// the RUNNER VERB'S CALLER held, and returns the prior pointer for
// caps_pop_grant (RULED: BEX-1 — cx-platform-flow#12 (a); flow.md §4.5, §5).
//
// A flow runner verb (`start`, `advance`, …) is a command: its body runs under
// (caller's grant ∩ its own `[effects [read] [write] [clock]]`), and the act
// seam is reached inside that extent — so without this an act declaring `net`,
// `env` or `subprocess` was refused CXER0271 whatever the process was granted.
// The act is not the runner's effect: it runs under the grant the operator (or
// the program) handed the runner, and its OWN `[effects]`, where the act's def
// declares one, narrows that again on the ordinary command path. Never a
// widening: the walk lifts only the contiguous run of `[effects]` narrowings
// installed by commands of ONE defining scope (the runner module's) at the top
// of the chain, and stops at anything else — a `[?with-caps]` set, a command of
// another module (an act that itself starts a flow keeps its own narrowing), or
// a set that is not a command narrowing at all, in which case nothing is lifted.
pub fn caps_push_runner_caller_grant() voidptr {
	saved := caps_tl_token()
	top_ptr := caps_cur()
	if top_ptr == unsafe { nil } {
		return saved
	}
	top := unsafe { &CapSet(top_ptr) }
	owner := top.narrowed_by
	if owner == unsafe { nil } {
		return saved
	}
	mut cur := top_ptr
	for cur != unsafe { nil } {
		c := unsafe { &CapSet(cur) }
		if c.narrowed_by != owner {
			break
		}
		cur = c.narrowed_from
	}
	caps_tl_set(cur)
	return saved
}

// caps_pop_grant restores the set caps_push_runner_caller_grant replaced.
pub fn caps_pop_grant(saved voidptr) {
	caps_restore(saved)
}

// CapDeny is one `[deny CAP (resource)?]` clause of a `[?with-caps]`
// narrowing (grammar [167a], security.md §3). An empty `resource` is the
// bare form — drop the whole capability. A non-empty one is a SCOPED deny:
// the capability survives, minus the named resource.
pub struct CapDeny {
pub:
	cap      string
	resource string
}

// caps_push_narrowed installs a NARROWED copy of the active set with each
// capability in `denied` cleared (spec/03-approved/core/security.md §3 — in-program
// narrowing is deny-only; a program can never widen). Returns the prior
// `g_active_caps` pointer so the caller restores it via `caps_restore`
// after the `[?with-caps]` body's dynamic extent (including on error).
fn caps_push_narrowed(denied []string) voidptr {
	mut ds := []CapDeny{cap: denied.len}
	for d in denied {
		ds << CapDeny{ cap: d }
	}
	return caps_push_denied(ds)
}

// caps_push_denied is caps_push_narrowed over (capability, resource) PAIRS
// — the shape grammar [167a] actually admits (#1332). A bare deny clears
// the capability flag. A SCOPED deny on `net` records the host spec on the
// narrowed set's `net_denied` list, which the net effect point matches with
// net_spec_matches — the same glob rule `--allow-net=host[:port]` uses, so
// deny and grant cannot disagree about what a spec covers.
//
// A scoped deny on a capability whose resource scoping is NOT enforced
// (read / write / env / …) narrows to the WHOLE capability rather than
// being dropped on the floor. That is fail-closed by construction — a deny
// that denies more than asked cannot widen authority — and it is the
// deliberate opposite of the GRANT surface, where an unenforceable
// `--allow-read=PATH` scope is REFUSED at startup because ignoring it would
// silently grant blanket authority (#1059). security.md §3 states both.
fn caps_push_denied(denies []CapDeny) voidptr {
	saved := caps_tl_token()
	mut c := cap_current_flags()
	// a narrowed set never bypasses the private-range deny set (L104: the
	// policy field belongs to the host opt-out, not to any interior set).
	c.private_range_allowed = false
	for d in denies {
		if d.resource == '' {
			set_cap_flag(mut c, d.cap, false)
			continue
		}
		if d.cap == 'net' {
			if d.resource !in c.net_denied {
				c.net_denied << d.resource
			}
			continue
		}
		set_cap_flag(mut c, d.cap, false)
	}
	nc := &CapSet{
		...c
	}
	caps_tl_set(voidptr(nc))
	return saved
}

// cap_net_denied_specs returns the SCOPED net denies installed by enclosing
// `[?with-caps [deny net RESOURCE]]` narrowings ([] = none). Accumulated
// across nesting: cap_current_flags carries the enclosing list forward, so
// an inner narrowing can only add.
fn cap_net_denied_specs() []string {
	td := cap_thread_net_denies()
	if caps_cur() == unsafe { nil } {
		return td
	}
	c := unsafe { &CapSet(caps_cur()) }
	mut out := c.net_denied.clone()
	for d in td {
		if d !in out {
			out << d
		}
	}
	return out
}

// ── thread-scoped net denies (cx-private#747, RULED: CK-10) ─────────────────
//
// A host that runs several features in one process narrows each feature's
// contract call by the hosts bound to every OTHER feature's gateways
// (xap_feature_distribution_market.md §6.3 "Per-feature network reach"). The
// host serves its requests on many threads at once, so that narrowing cannot
// be the process-wide set a `[?with-caps]` installs — one feature's restore
// would drop another's deny mid-call, a silent broadening. These denies are
// keyed by the calling THREAD, matched at the same net effect point as every
// scoped deny (cap_net_denied_specs), and carried into every thread a body
// spawns ([?async], [?worker], [?par] workers, the task scheduler), so a
// feature cannot shed its narrowing by spawning. A thread's entry is cleared
// when it ends: a later thread reusing its id inherits nothing.
const g_thread_net_denies_lock = &sync.RwMutex(sync.new_rwmutex())

__global (
	g_thread_net_denies map[u64][]string
)

// cap_thread_net_denies answers the calling thread's scoped net denies.
pub fn cap_thread_net_denies() []string {
	mut l := unsafe { g_thread_net_denies_lock }
	l.rlock()
	defer { l.runlock() }
	if g_thread_net_denies.len == 0 {
		return []
	}
	return (g_thread_net_denies[cap_thread_id()] or { []string{} }).clone()
}

// caps_thread_push_net_denies adds `hosts` (each a `host[:port]` spec, the
// --allow-net rule) to the calling thread's scoped net denies and answers the
// list it replaced, for caps_thread_pop_net_denies. Deny-only: it can add,
// never remove.
pub fn caps_thread_push_net_denies(hosts []string) []string {
	mut l := unsafe { g_thread_net_denies_lock }
	l.lock()
	defer { l.unlock() }
	tid := cap_thread_id()
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	prev := unsafe { if tid in g_thread_net_denies { g_thread_net_denies[tid] } else { []string{} } }
	mut next := prev.clone()
	for h in hosts {
		if h != '' && h !in next {
			next << h
		}
	}
	if next.len > 0 {
		g_thread_net_denies[tid] = next
	}
	return prev
}

// caps_thread_adopt_net_denies installs, on a freshly spawned thread, the
// scoped net denies its spawner held (captured with cap_thread_net_denies at
// the spawn). Answers whether it installed any — the thread then clears them
// with caps_thread_pop_net_denies([]) when it ends.
pub fn caps_thread_adopt_net_denies(nd []string) bool {
	if nd.len == 0 {
		return false
	}
	caps_thread_push_net_denies(nd)
	return true
}

// caps_thread_pop_net_denies restores the calling thread's list to `prev`
// (what caps_thread_push_net_denies answered); an empty `prev` clears it.
pub fn caps_thread_pop_net_denies(prev []string) {
	mut l := unsafe { g_thread_net_denies_lock }
	l.lock()
	defer { l.unlock() }
	tid := cap_thread_id()
	if prev.len == 0 {
		g_thread_net_denies.delete(tid)
	} else {
		g_thread_net_denies[tid] = prev.clone()
	}
}

// ── C4: the capability set as a CX value (L104, #713 item 5) ─────────────────
//
// security.md C4: the ACTIVE set is exposed as an introspectable CX value —
// a canonical map over the closed nine-name list. Canonical form (L104):
//   - granted-unscoped capability  → `true`
//   - granted-scoped capability    → a SORTED sequence of canonicalized
//     scope strings (host globs lower-cased; path roots trailing-slash
//     normalized; env names / executables sorted case-sensitively)
//   - ungranted capability         → ABSENT (the canonical minimal form)
//   - the private-range-policy field (`private-range-allowed: true`) rides
//     ONLY when set — so the --allow-all opt-out and the explicit nine-name
//     grant list produce two DIFFERENT canonical values differing exactly
//     in the one behavior that differs.
// Entries are emitted pre-sorted by key so the constructed value IS its
// canonical form. This is the caps component of the stream-5 [computation]
// record and the [$caps] introspection result.

// caps_scope_canonical canonicalizes one scope list for the C4 value:
// lower-case iff `lower` (host globs — DNS names are case-insensitive),
// strip a trailing '/' from path roots (never the bare root itself),
// dedupe, sort.
fn caps_scope_canonical(scopes []string, lower bool) []string {
	mut out := []string{cap: scopes.len}
	for s in scopes {
		mut t := s.trim_space()
		if t == '' {
			continue
		}
		if lower {
			t = t.to_lower()
		}
		for t.len > 1 && t.ends_with('/') {
			t = t[..t.len - 1]
		}
		if t !in out {
			out << t
		}
	}
	out.sort()
	return out
}

// caps_value_scope_for returns the canonicalized scope list attached to one
// capability name ([] = unscoped).
fn caps_value_scope_for(c &CapSet, cap string) []string {
	return match cap {
		'read' { caps_scope_canonical(c.read_roots, false) }
		'write' { caps_scope_canonical(c.write_roots, false) }
		'net' { caps_scope_canonical(c.net_hosts, true) }
		'env' { caps_scope_canonical(c.env_names, false) }
		'subprocess' { caps_scope_canonical(c.exec_allow, false) }
		else { []string{} }
	}
}

// caps_to_cx_value materialises the ACTIVE capability set as the C4
// canonical CX map value. The empty (nil) set is the empty map.
pub fn caps_to_cx_value() cx.Node {
	mut entries := []cx.MapEntry{}
	if caps_cur() == unsafe { nil } || cap_thread_revoked() {
		return cx.mk_empty_map()
	}
	c := unsafe { &CapSet(caps_cur()) }
	// capability_names() is not sorted (it mirrors the CapSet field order);
	// the canonical value sorts keys, with the policy field in its sorted slot.
	mut keys := capability_names().clone()
	if c.private_range_allowed {
		keys << 'private-range-allowed'
	}
	keys.sort()
	for k in keys {
		if k == 'private-range-allowed' {
			entries << cx.mk_entry(k, cx.mk_bool(true))
			continue
		}
		if !cap_allowed(k) {
			continue // ungranted = absent (canonical minimal form)
		}
		scopes := caps_value_scope_for(c, k)
		if scopes.len == 0 {
			entries << cx.mk_entry(k, cx.mk_bool(true))
			continue
		}
		mut items := []cx.Node{cap: scopes.len}
		for s in scopes {
			items << cx.mk_string(s)
		}
		entries << cx.mk_entry(k, cx.mk_element(cx.Element{ name: seq_marker_name, items: items }))
	}
	return cx.mk_map(entries)
}
