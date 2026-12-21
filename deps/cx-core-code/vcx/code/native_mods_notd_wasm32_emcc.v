@[has_globals]
module code

import os
import strings

// ── the library texts an image was built from (https://github.com/cx-home/cx-core-code/issues/358) ──
//
// A `cx build --native` executable (OUT) links the units its training run
// generated, and a unit holds the code of every callee it inlined — a
// library's function as much as the program's own. A library the executable
// resolves at run time (one it does not carry: a `pkg:` library, a file it
// reads off disk, an https library from the module cache or the network) can
// load other bytes than the training run's, accepted by its lock row; a unit
// compiled from the old text then answered with the old code while `cx build`'s
// OUT ran the new one (21000 vs 42 on the issue's program).
//
// So the training run notes each library it resolved at run time — its module
// key and the digest of its text (native_module_note) — in emit/mods.txt, and
// `cx build --native` puts the list in the table object (cxn_aot_mods). OUT
// notes each library it resolves at run time the same way: a key the training
// run did not resolve, or a text whose digest differs, turns the image's
// units off for the rest of the run (native_aot_stale) — every def and form
// runs on the interpreter, from the text the loader verified, as in `cx
// build`'s OUT. A refusal would stop a program whose bytes the lock accepts;
// the interpreter runs exactly those bytes, so the two executables answer the
// same. Libraries the executable carries never differ from the training run's
// (it ran on the same payload) and are not noted.

__global (
	// g_native_mods: the training run's notes (module key -> text digest)
	g_native_mods      map[string]string
	// g_native_mods_in: the image's notes (cxn_aot_mods), read once
	g_native_mods_in   map[string]string
	g_native_mods_read bool
	// g_native_aot_stale: OUT resolved a library at run time whose text is
	// not the training run's — the image's units are off for this run
	g_native_aot_stale bool
)

fn C.cxn_aot_mods() &char

// native_aot_stale: the image's units are not for this run's library texts
fn native_aot_stale() bool {
	return g_native_aot_stale
}

// native_module_note notes a library resolved at run time (not carried by the
// executable): KEY, the loader's module key, and DIGEST, its text's digest. In
// the training run it is written to the emit dir; in OUT, a key the training
// run did not note or a different digest turns the image's units off.
fn native_module_note(key string, digest string) {
	if native_train {
		g_native_mu.lock()
		g_native_mods[key] = digest
		mut ks := g_native_mods.keys()
		ks.sort()
		mut s := strings.new_builder(256)
		for k in ks {
			s.writeln('${k}\t${g_native_mods[k]}')
		}
		g_native_mu.unlock()
		os.mkdir_all(native_emit_dir) or {}
		os.write_file(os.join_path(native_emit_dir, 'mods.txt'), s.str()) or {}
		return
	}
	if !native_aot {
		return
	}
	g_native_mu.lock()
	if !g_native_mods_read {
		g_native_mods_read = true
		text := unsafe { cstring_to_vstring(C.cxn_aot_mods()) }
		for line in text.split_into_lines() {
			if idx := line.index('\t') {
				g_native_mods_in[line[..idx]] = line[idx + 1..]
			}
		}
	}
	trained := g_native_mods_in[key] or { '' }
	if trained == digest || g_native_aot_stale {
		g_native_mu.unlock()
		return
	}
	g_native_aot_stale = true
	g_native_mu.unlock()
	native_try_off_set(true)
	if native_trace {
		why := if trained == '' {
			'not resolved by the training run'
		} else {
			'text differs from the training run'
		}
		native_tr('cx-native: image off: library ${key} ${why}')
	}
}
