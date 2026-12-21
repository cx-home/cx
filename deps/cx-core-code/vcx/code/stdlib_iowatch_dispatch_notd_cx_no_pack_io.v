module code

import cx

// stdlib_iowatch_dispatch_notd_cx_no_pack_io.v — the io-pack half of the
// continuous filesystem watch: the three `io-watch*` verbs as the `io`
// pack dispatches them (spec/03-approved/stdlib/io.md §3.7), riding the
// engine in stdlib_iowatch.v. RING 1 since RS-5 (#1591 item 7): the watch
// IS `cx-stdlib/io`'s `[io:watch]` and imports nothing above the ring, so it
// sits beside the rest of the io pack instead of under vcx/platform — where
// it was misfiled at the I3 split, reached only through the platform's
// registry and absent from every profile that never imports platform.
//
// The split into two files is the pack line, not a design: the engine —
// Watcher, its OS backends and the [?receive]/[?select] arms — reads no
// io-pack helper and compiles in every profile (the darwin/linux backends
// are OS-suffixed files and cannot also carry the pack suffix, V reads one
// or the other); the verbs below read the io pack's argument helpers, so
// they carry the `_notd_cx_no_pack_io` suffix and leave the embed profile
// with `io_stdlib_builtin`, exactly as the rest of the pack does.

// ── dispatch entry (called from io_stdlib_builtin's match) ──────────

// iowatch_dispatch handles the three watch verbs. Returns none for any
// other name so the io match falls through unchanged.
pub fn iowatch_dispatch(name string, args []cx.Node) ?cx.Node {
	match name {
		'io-watch' {
			path := io_arg_str(args[0]) or { return none }
			return watcher_open(path)
		}
		'io-watch-next' {
			id := watch_id_of(args[0]) or {
				return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: expected a watch handle element')
			}
			mut w := watch_lookup(id) or {
				return mk_err('cx-err:CXER3409', 'E_IO_HANDLE_CLOSED: watch-next')
			}
			timeout := if args.len > 1 { io_arg_int(args[1]) or { i64(-1) } } else { i64(-1) }
			return watcher_next(mut w, timeout)
		}
		'io-watch-close' {
			id := watch_id_of(args[0]) or { return io_null() }
			return watcher_close(id)
		}
		else {
			return none
		}
	}
}

// ── the registry entries (ring1_register.v) ──────────────────────────────────────────────────────────────────────────────────────

// iowatch_stdlib_builtin claims the §3.7 watch verbs on the registry's
// env-free chain, carrying the read-path capability gate WITH the pack:
// the gate used to live in io_stdlib_builtin (Ring 1), but the registry
// probe precedes the io pack in the dispatch chain, so the pack gates
// itself fail-closed BEFORE any effect — identical denial value, same
// cap_guard. watch-close needs no capability (like io-close); the
// io-107 denial lane is the inner [$io:watch]'s read gate.
pub fn iowatch_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if name == 'io-watch' {
		// the constructor answers on the env-aware arm (#762 V4 — the
		// handle is closeable, and the stamp needs the program's
		// closeable registry): fall through.
		return none
	}
	if name == 'io-watch-next' {
		if d := cap_guard('read', name) {
			return d
		}
	}
	return iowatch_dispatch(name, args)
}

// iowatch_stdlib_builtin_env — the env-aware constructor arm (#762 V4):
// the returned watch handle is closeable (SAP §5.1; [?with-open]/[?close]
// share the stamp — the close IS watch-close, idempotent).
pub fn iowatch_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if name != 'io-watch' {
		return none
	}
	if d := cap_guard('read', name) {
		return d
	}
	// the watched DIRECTORY is the candidate; `io-watch-next` rides the
	// handle this open admitted (RULED: 1061-a (5)).
	if args.len > 0 {
		if p := io_arg_str(args[0]) {
			if d := caps_path_guard('read', p) {
				return d
			}
		}
	}
	h := iowatch_dispatch(name, args) or { return none }
	if h.is_element() {
		if h.element_head().name == 'watch' {
			wid := h.element().attr('handle').int()
			return bus_stamp_closeable(h, 'io-watch-close', fn [wid] () ! {
				watcher_close(wid)
			}, mut env)
		}
	}
	return h
}
