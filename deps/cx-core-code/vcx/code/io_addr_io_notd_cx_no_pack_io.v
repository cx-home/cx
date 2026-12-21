module code

import cx
import os
import time as vtime

// io_addr_io_notd_cx_no_pack_io.v — the address dispatcher of cx-stdlib/io and
// its first carrier, the local file system (io.md "Addresses";
// https://github.com/cx-home/cx-private/issues/2125, DESIGN-2125 §3.1–3.6).
//
// io_stdlib_builtin asks io_addr_route first for every call whose path
// argument is spelled as an address (io_is_address). A `file://` address is
// the local path it names and runs the very arm a plain path runs. Any other
// scheme goes to the carrier registered for it (io_register_carrier); a scheme
// no carrier serves in this build, and a call no remote carrier carries
// (watch, lock, symlink, readlink, temp-file, open, copy, glob, walk, …),
// answer CXER3412. A remote address charges `net` for its host — never `read`
// or `write`, so a read grant alone never opens a network door.
//
// update-file (io_update_file) is the one new call: it replaces a file that
// EXISTS; with if-version only while the file is still at that version (else
// CXER3417 E_IO_CHANGED); its fn form is read -> fn -> conditional write,
// retried on CHANGED.

#include "@VMODROOT/code/cx_io_version.h"

fn C.cx_io_mtime_ns(p &char) i64

// the calls a remote carrier carries; the address is their first argument
const io_addr_remote_calls = ['io-read-file', 'io-read-file-bytes', 'io-read-file-lines',
	'io-write-file', 'io-write-file-bytes', 'io-write-file-lines', 'io-append-file',
	'io-append-file-bytes', 'io-stat', 'io-exists', 'io-is-file', 'io-is-directory', 'io-size',
	'io-modified-time', 'io-remove', 'io-rename', 'io-list-dir', 'io-make-dir', 'io-update-file']

// io_update_retries — how often the fn form of update-file re-reads after a
// CHANGED before it answers CHANGED itself.
const io_update_retries = 8

// ── the local carrier ───────────────────────────────────────────────────

pub struct IoLocalCarrier {}

// io_local_version answers the local version token: mtime in nanoseconds and
// size, '<ns>-<size>'. '' when the file cannot be stat'ed.
pub fn io_local_version(path string) string {
	ns := C.cx_io_mtime_ns(&char(path.str))
	if ns < 0 {
		return ''
	}
	return '${ns}-${os.file_size(path)}'
}

fn io_local_fail(path string, e IError) IoFail {
	msg := e.msg()
	low := msg.to_lower()
	errno := e.code()
	class := if errno == C.ENOENT || low.contains('no such file') {
		'not-found'
	} else if errno == C.EROFS || low.contains('read-only file system') {
		'read-only'
	} else if errno == C.EACCES || errno == C.EPERM || low.contains('permission denied') {
		'permission'
	} else if errno == C.EEXIST {
		'exists'
	} else if errno == C.ENOTDIR || low.contains('not a directory') {
		'not-directory'
	} else if errno == C.EISDIR || low.contains('is a directory') {
		'is-directory'
	} else if errno == C.ENOTEMPTY || low.contains('not empty') {
		'not-empty'
	} else {
		'os'
	}
	return IoFail{
		class:   class
		cause:   if errno != 0 { 'errno ${errno}' } else { '' }
		message: '${path}: ${msg}'
	}
}

fn io_local_entry(path string) IoEntry {
	kind := if os.is_link(path) {
		'symlink'
	} else if os.is_dir(path) {
		'directory'
	} else if os.is_file(path) {
		'file'
	} else {
		'other'
	}
	sz := if kind == 'directory' { i64(0) } else { i64(os.file_size(path)) }
	return IoEntry{
		name:     os.file_name(path)
		kind:     kind
		size:     sz
		modified: io_unix_to_iso(os.file_last_mod_unix(path))
		version:  io_local_version(path)
	}
}

pub fn (c IoLocalCarrier) stat(a IoAddr, b IoBinding) !IoEntry {
	if !os.exists(a.path) && !os.is_link(a.path) {
		return IoFail{
			class:   'not-found'
			cause:   'ENOENT'
			message: a.path
		}
	}
	return io_local_entry(a.path)
}

pub fn (c IoLocalCarrier) read(a IoAddr, b IoBinding, offset i64, limit i64) ![]u8 {
	if !os.exists(a.path) {
		return IoFail{
			class:   'not-found'
			cause:   'ENOENT'
			message: a.path
		}
	}
	data := os.read_bytes(a.path) or { return io_local_fail(a.path, err) }
	if offset >= data.len {
		return []u8{}
	}
	end := if limit < 0 || offset + limit > data.len { i64(data.len) } else { offset + limit }
	return data[offset..end]
}

// io_local_lock_fd takes an exclusive advisory lock on `path` (opened read
// only) for the version check and the rename of a conditional write; -1 when
// the file cannot be opened.
fn io_local_lock_fd(path string) int {
	$if windows {
		return -1
	} $else {
		fd := int(C.open(&char(path.str), i32(C.O_RDONLY)))
		if fd < 0 {
			return -1
		}
		C.flock(fd, 2) // LOCK_EX
		return fd
	}
}

fn io_local_unlock_fd(fd int) {
	$if !windows {
		if fd >= 0 {
			C.flock(fd, 8) // LOCK_UN
			C.close(fd)
		}
	}
}

pub fn (c IoLocalCarrier) write(a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry {
	path := a.path
	exists := os.exists(path)
	match cond.kind {
		'must-not-exist' {
			if exists {
				return IoFail{
					class:   'exists'
					cause:   'EEXIST'
					message: path
				}
			}
		}
		'must-exist', 'version' {
			if !exists {
				return IoFail{
					class:   'not-found'
					cause:   'ENOENT'
					message: path
				}
			}
		}
		else {}
	}
	if exists && os.is_dir(path) {
		return IoFail{
			class:   'is-directory'
			cause:   'EISDIR'
			message: path
		}
	}
	// the whole file first under a temporary name beside it, then one rename:
	// a reader never sees half of it
	g_io_temp_counter++
	tmp := os.join_path(os.dir(path), '.${os.file_name(path)}.cx-update-${os.getpid()}-${g_io_temp_counter}')
	os.write_file_array(tmp, data) or { return io_local_fail(path, err) }
	if exists {
		// keep the file's permission bits across the replace
		if st := os.stat(path) {
			os.chmod(tmp, int(st.mode & 0o7777)) or {}
		}
	}
	lfd := if cond.kind == 'version' { io_local_lock_fd(path) } else { -1 }
	if cond.kind == 'version' {
		now := io_local_version(path)
		if now == '' {
			io_local_unlock_fd(lfd)
			os.rm(tmp) or {}
			return IoFail{
				class:   'not-found'
				cause:   'ENOENT'
				message: path
			}
		}
		if now != cond.version {
			io_local_unlock_fd(lfd)
			os.rm(tmp) or {}
			return IoFail{
				class:   'changed'
				cause:   'version ${now}'
				message: '${path} is at version ${now}, not ${cond.version}'
			}
		}
	}
	os.rename(tmp, path) or {
		io_local_unlock_fd(lfd)
		os.rm(tmp) or {}
		return io_local_fail(path, err)
	}
	io_local_unlock_fd(lfd)
	return io_local_entry(path)
}

pub fn (c IoLocalCarrier) append(a IoAddr, b IoBinding, data []u8) !IoEntry {
	mut f := os.open_append(a.path) or { return io_local_fail(a.path, err) }
	f.write(data) or {
		f.close()
		return io_local_fail(a.path, err)
	}
	f.close()
	return io_local_entry(a.path)
}

pub fn (c IoLocalCarrier) remove(a IoAddr, b IoBinding) ! {
	if !os.exists(a.path) && !os.is_link(a.path) {
		return IoFail{
			class:   'not-found'
			cause:   'ENOENT'
			message: a.path
		}
	}
	os.rm(a.path) or { return io_local_fail(a.path, err) }
}

pub fn (c IoLocalCarrier) rename(from IoAddr, to IoAddr, b IoBinding) ! {
	os.rename(from.path, to.path) or { return io_local_fail(from.path, err) }
}

pub fn (c IoLocalCarrier) list(a IoAddr, b IoBinding) ![]IoEntry {
	if !os.is_dir(a.path) {
		return IoFail{
			class:   if os.exists(a.path) { 'not-directory' } else { 'not-found' }
			message: a.path
		}
	}
	names := os.ls(a.path) or { return io_local_fail(a.path, err) }
	mut out := []IoEntry{cap: names.len}
	for n in names {
		out << io_local_entry(os.join_path(a.path, n))
	}
	return out
}

pub fn (c IoLocalCarrier) mkdir(a IoAddr, b IoBinding) ! {
	os.mkdir(a.path) or { return io_local_fail(a.path, err) }
}

// io_addr_init registers the local carrier as `file` once.
fn io_addr_init() {
	if 'file' !in g_io_carrier_names {
		io_register_carrier('file', IoLocalCarrier{})
	}
}

// ── the dispatcher ──────────────────────────────────────────────────────

// io_addr_arg answers the address spelled by argument `i`, or none when it
// is a local path (or absent / not a string).
@[inline]
fn io_addr_arg(args []cx.Node, i int) ?string {
	if i >= args.len {
		return none
	}
	s := io_arg_str(args[i]) or { return none }
	if s.len < 6 || !io_is_address(s) {
		return none
	}
	return s
}

// io_addr_route answers the call when it names an address; none for a call
// on local paths only, which io_stdlib_builtin then runs as before.
fn io_addr_route(name string, args []cx.Node) ?cx.Node {
	idxs := if name == 'io-update-file' { io_path_args_first } else { io_path_arg_indexes(name) }
	if idxs.len == 0 {
		return none
	}
	mut any := false
	for i in idxs {
		if _ := io_addr_arg(args, i) {
			any = true
			break
		}
	}
	if !any {
		return none
	}
	op := name.all_after('io-')
	// every address argument parses; file:// becomes its local path
	mut local := args.clone()
	mut remote := []IoAddr{}
	mut spell := ''
	mut user := ''
	for i in idxs {
		// a local path beside an address (rename across) stays as it is
		s := io_addr_arg(args, i) or { continue }
		a, u := io_addr_parse(s) or { return io_fail_err(op, s, err) }
		if a.scheme == 'file' {
			local[i] = io_str(a.path)
			continue
		}
		remote << a
		if spell == '' {
			spell = s
			user = u
		}
	}
	if remote.len == 0 {
		// file:// only: the very arm a plain path runs
		return io_stdlib_builtin(name, local)
	}
	a := remote[0]
	// a call no remote carrier carries, or a two-path call that mixes a
	// remote address with anything but the same carrier and host
	if name !in io_addr_remote_calls {
		return mk_err('cx-err:CXER3412', 'E_IO_UNSUPPORTED: ${op} ${spell}: not carried on an ${a.scheme} address (io.md "Addresses")')
	}
	if name == 'io-rename' && (remote.len != 2 || remote[1].scheme != a.scheme
		|| remote[1].host != a.host || remote[1].port != a.port) {
		return mk_err('cx-err:CXER3412', 'E_IO_UNSUPPORTED: rename ${spell}: a rename stays on one carrier and host')
	}
	// a remote address charges `net` for its host (DESIGN-2125 §3.6); the
	// carrier's client runs the scoped grant and the SSRF guard at its dial.
	// The grant is judged BEFORE the carrier is looked up (as update-file
	// does), so a program without `net` reads the one answer CXER0271 in
	// every build — whether this build carries the scheme is told only to a
	// program that may use the network.
	if d := cap_guard('net', '${op} ${a.scheme}://${a.host}') {
		return d
	}
	io_addr_init()
	carrier := io_carrier_for(a.scheme) or {
		return mk_err('cx-err:CXER3412', 'E_IO_UNSUPPORTED: ${op} ${spell}: this build carries no ${a.scheme}')
	}
	b0 := io_binding_for(spell) or { IoBinding{} }
	b := if user != '' && b0.user == '' {
		IoBinding{
			...b0
			user: user
		}
	} else {
		b0
	}
	return io_addr_remote(name, op, spell, carrier, a, remote, b, args)
}

fn io_addr_remote(name string, op string, spell string, carrier IoCarrier, a IoAddr, remote []IoAddr, b IoBinding, args []cx.Node) ?cx.Node {
	match name {
		'io-read-file' {
			data := carrier.read(a, b, 0, -1) or { return io_fail_err(op, spell, err) }
			if !utf8_validate(data) {
				return mk_err('cx-err:CXER3400', 'E_IO_ENCODING_INVALID: read-file ${spell}: invalid UTF-8')
			}
			return io_str(data.bytestr())
		}
		'io-read-file-bytes' {
			data := carrier.read(a, b, 0, -1) or { return io_fail_err(op, spell, err) }
			return io_bytes(data)
		}
		'io-read-file-lines' {
			data := carrier.read(a, b, 0, -1) or { return io_fail_err(op, spell, err) }
			lines := data.bytestr().split_into_lines()
			mut out := []cx.Node{cap: lines.len}
			for l in lines {
				out << io_str(l)
			}
			return io_seq(out)
		}
		'io-write-file', 'io-write-file-bytes', 'io-write-file-lines' {
			if args.len < 2 {
				return none
			}
			data := io_addr_content(name, args[1]) or { return none }
			carrier.write(a, b, data, IoCond{}) or { return io_fail_err(op, spell, err) }
			return io_null()
		}
		'io-append-file', 'io-append-file-bytes' {
			if args.len < 2 {
				return none
			}
			data := io_addr_content(name, args[1]) or { return none }
			carrier.append(a, b, data) or { return io_fail_err(op, spell, err) }
			return io_null()
		}
		'io-update-file' {
			return io_update_with(carrier, a, b, op, spell, args)
		}
		'io-stat' {
			e := carrier.stat(a, b) or { return io_fail_err(op, spell, err) }
			return io_entry_stat_element(spell, e)
		}
		'io-exists', 'io-is-file', 'io-is-directory' {
			e := carrier.stat(a, b) or {
				if err is IoFail && err.class == 'not-found' {
					return io_bool(false)
				}
				return io_fail_err(op, spell, err)
			}
			return io_bool(match name {
				'io-is-file' { e.kind == 'file' }
				'io-is-directory' { e.kind == 'directory' }
				else { true }
			})
		}
		'io-size' {
			e := carrier.stat(a, b) or { return io_fail_err(op, spell, err) }
			return io_int(e.size)
		}
		'io-modified-time' {
			e := carrier.stat(a, b) or { return io_fail_err(op, spell, err) }
			return io_datetime(e.modified)
		}
		'io-remove' {
			carrier.remove(a, b) or { return io_fail_err(op, spell, err) }
			return io_null()
		}
		'io-rename' {
			carrier.rename(a, remote[1], b) or { return io_fail_err(op, spell, err) }
			return io_null()
		}
		'io-list-dir' {
			es := carrier.list(a, b) or { return io_fail_err(op, spell, err) }
			mut out := []cx.Node{cap: es.len}
			for e in es {
				out << io_str(e.name)
			}
			return io_seq(out)
		}
		'io-make-dir' {
			carrier.mkdir(a, b) or { return io_fail_err(op, spell, err) }
			return io_null()
		}
		else {
			return mk_err('cx-err:CXER3412', 'E_IO_UNSUPPORTED: ${op} ${spell}')
		}
	}
}

// io_addr_content answers the octets a write / append call writes.
fn io_addr_content(name string, v cx.Node) ?[]u8 {
	if name.ends_with('-lines') {
		lines := io_seq_strings(v) or { return none }
		return lines.join('\n').bytes()
	}
	if s := io_arg_str(v) {
		return s.bytes()
	}
	return io_arg_bytes(v)
}

// io_entry_stat_element answers the [stat] element of a carrier's entry, the
// same attributes a local stat answers where the carrier knows them.
fn io_entry_stat_element(where string, e IoEntry) cx.Node {
	mut unix := i64(0)
	if e.modified != '' {
		if t := vtime.parse_iso8601(e.modified) {
			unix = t.unix()
		}
	}
	return cx.mk_element(cx.Element{
		name:  'stat'
		attrs: [
			cx.Attribute{
				name:  'path'
				value: cx.sv_of(where)
			},
			cx.Attribute{
				name:  'size'
				value: cx.sv_of(e.size)
			},
			cx.Attribute{
				name:  'is-file'
				value: cx.sv_of(e.kind == 'file')
			},
			cx.Attribute{
				name:  'is-directory'
				value: cx.sv_of(e.kind == 'directory')
			},
			cx.Attribute{
				name:  'is-symlink'
				value: cx.sv_of(e.kind == 'symlink')
			},
			cx.Attribute{
				name:  'modified'
				value: cx.sv_of(unix)
			},
			cx.Attribute{
				name:  'version'
				value: cx.sv_of(e.version)
			},
		]
	})
}

// ── update-file ─────────────────────────────────────────────────────────

// io_update_version answers the if-version option of update-file's third
// argument ('' = none).
fn io_update_version(args []cx.Node) string {
	if args.len < 3 {
		return ''
	}
	m := io_opts(args[2])
	if v := m['if-version'] {
		return io_arg_str(v) or { '' }
	}
	return ''
}

// io_update_with runs the content form of update-file over a carrier: the
// file must exist; with if-version it must still be at that version.
fn io_update_with(carrier IoCarrier, a IoAddr, b IoBinding, op string, spell string, args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return none
	}
	data := io_addr_content('io-update-file', args[1]) or { return none }
	v := io_update_version(args)
	cond := if v != '' {
		IoCond{
			kind:    'version'
			version: v
		}
	} else {
		IoCond{
			kind: 'must-exist'
		}
	}
	e := carrier.write(a, b, data, cond) or { return io_fail_err(op, spell, err) }
	_ = e
	return io_null()
}

// io_update_local runs update-file's content form on a local path (a plain
// path or a file:// address) through the local carrier.
fn io_update_local(path string, args []cx.Node) ?cx.Node {
	io_addr_init()
	carrier := io_carrier_for('file') or { return none }
	return io_update_with(carrier, IoAddr{
		scheme: 'file'
		path:   path
	}, IoBinding{}, 'update-file', path, args)
}

// io_update_fn runs update-file's fn form: read the file and its version,
// apply the fn to its content, write the answer only if the file is still at
// that version; on CHANGED read again, up to io_update_retries times.
fn io_update_fn(args []cx.Node, mut env MatchEnv) ?cx.Node {
	s := io_arg_str(args[0]) or { return none }
	mut where := s
	mut a := IoAddr{
		scheme: 'file'
		path:   s
	}
	mut b := IoBinding{}
	if io_is_address(s) {
		pa, user := io_addr_parse(s) or { return io_fail_err('update-file', s, err) }
		a = pa
		if a.scheme != 'file' {
			if d := cap_guard('net', 'update-file ${a.scheme}://${a.host}') {
				return d
			}
			b0 := io_binding_for(s) or { IoBinding{} }
			b = if user != '' && b0.user == '' {
				IoBinding{
					...b0
					user: user
				}
			} else {
				b0
			}
		}
	}
	if a.scheme == 'file' {
		// the local path is judged under BOTH root sets, as edit-file's is
		if d := cap_guard('read', 'update-file') {
			return d
		}
		if d := cap_guard('write', 'update-file') {
			return d
		}
		if d := caps_path_guard('read', a.path) {
			return d
		}
		if d := caps_path_guard('write', a.path) {
			return d
		}
		where = a.path
	}
	io_addr_init()
	carrier := io_carrier_for(a.scheme) or {
		return mk_err('cx-err:CXER3412', 'E_IO_UNSUPPORTED: update-file ${s}: this build carries no ${a.scheme}')
	}
	for _ in 0 .. io_update_retries {
		e := carrier.stat(a, b) or { return io_fail_err('update-file', where, err) }
		data := carrier.read(a, b, 0, -1) or { return io_fail_err('update-file', where, err) }
		cur := if utf8_validate(data) { io_str(data.bytestr()) } else { io_bytes(data) }
		r := apply_fn_value(args[1], [cur], mut env) or { return err_to_node(err) }
		if is_err_node(r) {
			return r
		}
		out := io_addr_content('io-update-file', meta_unwrap(r)) or {
			return mk_err('cx-err:CXER0100', 'E_TYPE: update-file: the fn must answer a string or bytes')
		}
		cond := if e.version != '' {
			IoCond{
				kind:    'version'
				version: e.version
			}
		} else {
			IoCond{
				kind: 'must-exist'
			}
		}
		carrier.write(a, b, out, cond) or {
			if err is IoFail && err.class == 'changed' {
				continue
			}
			return io_fail_err('update-file', where, err)
		}
		return io_null()
	}
	return mk_err('cx-err:CXER3417', 'E_IO_CHANGED: update-file ${where}: changed under every one of ${io_update_retries} tries')
}

// io_bind_call runs io:bind: [$io:bind "sftp://h/root/" {auth: …, known-hosts: …}].
fn io_bind_call(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return none
	}
	prefix := io_arg_str(args[0]) or { return none }
	a, user := io_addr_parse(prefix) or { return io_fail_err('bind', prefix, err) }
	if a.scheme == 'file' {
		return mk_err('cx-err:CXER3412', 'E_IO_UNSUPPORTED: bind ${prefix}: a local path takes no binding')
	}
	m := io_opts(args[1])
	mut rows := map[string]string{}
	mut kept := map[string]cx.Node{}
	for k, v in m {
		// a credential is a [?secret] value under any key, kept beside the
		// binding and never rendered into it; a bare value under a credential
		// key is refused here, as a password inside an address is.
		if is_secret_wrapper(v) {
			kept[k] = v
			continue
		}
		if k in io_binding_credential_fields {
			return io_fail_err('bind', prefix, IoFail{
				class:   'auth'
				cause:   'CXER6310'
				message: '${k} for ${prefix} is a bare value; bind a [?secret] value'
			})
		}
		rows[k] = io_arg_str(v) or { v.str() }
	}
	io_bind_forget(prefix)
	for k, v in kept {
		io_bind_secret(prefix, k, v)
	}
	io_bind(IoBinding{
		prefix:      prefix
		user:        rows['user'] or { user }
		auth:        if 'auth' in kept { 'bound' } else { '' }
		known_hosts: rows['known-hosts'] or { '' }
		tls:         rows['tls'] or { '' }
		region:      rows['region'] or { '' }
		endpoint:    rows['endpoint'] or { '' }
		rows:        rows
	})
	return io_null()
}
