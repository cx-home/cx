module code

// module_image_command_lazy_test.v — https://github.com/cx-home/cx-core-code/issues/456
// (connector 61's peak: the cx binary's own text made resident): a bundled
// module's plain command — [effects …], not idempotent, no compensation — is
// built lazily from its text (cx-core-code#378 P4), but its image record kept
// no lazy head, so a module scope built from the image parsed every command
// whole from its text at each [?lib] (def_full in ensure_module_scope): 26
// commands of the connector, audit and journal texts. The rows: the second
// [?lib] of such a module, from its image, reads no def's text, and its
// command still runs and still refuses what its contract refuses.
import cx
import os

const micl_name = 'cx-stdlib/zzq-micl'
const micl_bad = 'cx-stdlib/zzq-micl-bad'

fn micl_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx-micl-${tag}-${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	os.setenv('CX_MODULE_CACHE', d, true)
	os.unsetenv('CX_MODULE_IMAGE_CACHE')
	return d
}

fn micl_register() {
	if micl_name !in g_product_source_names {
		register_bundled_source(micl_name, '[?def stamp scope=public impure [effects [clock]] [returns int] (\$n::int)\n  [+ \$n 1]]\n[?def twice scope=public pure [returns int] (\$n::int) [* \$n 2]]\n') or {
			panic(err)
		}
		register_bundled_source(micl_bad, '[?def nope scope=public impure [effects [zzq-no-such-cap]] [returns int] (\$n::int)\n  [+ \$n 1]]\n') or {
			panic(err)
		}
	}
}

fn micl_run(name string, body string) !string {
	prog := cx.parse_program("[?lib '${name}' as=m]\n${body}")!
	caps_set_all()
	mut env := new_env()
	r := eval(prog.body, mut env)!
	return r.str()
}

fn test_a_command_s_scope_built_from_its_module_image_reads_no_def_text() {
	micl_register()
	d := micl_dir('cmd')
	defer {
		os.rmdir_all(d) or {}
	}
	first := micl_run(micl_name, '[\$m:stamp 41]') or { panic(err) }
	assert os.walk_ext(os.join_path(d, 'images'), '').len > 0, 'the first [?lib] wrote the image'
	g_def_text_reads = 0
	g_br_probe = true
	prog := cx.parse_program("[?lib '${micl_name}' as=m]\n1") or { panic(err) }
	caps_set_all()
	mut env := new_env()
	eval(prog.body, mut env) or { panic(err) }
	g_br_probe = false
	assert g_def_text_reads == 0, 'the [?lib] from the image parsed ${g_def_text_reads} def(s) from their text: the command [stamp] has no lazy head in its record'
	second := micl_run(micl_name, '[\$m:stamp 41]') or { panic(err) }
	assert first == second && second.contains('42'), 'the lazy command answers as the eager one: ${first} / ${second}'
}

fn test_a_command_that_fails_its_contract_is_still_refused_at_its_lib() {
	micl_register()
	d := micl_dir('bad')
	defer {
		os.rmdir_all(d) or {}
	}
	for k in 0 .. 2 {
		if r := micl_run(micl_bad, '1') {
			assert false, 'load ${k}: an unknown capability in [effects] answered ${r}'
		} else {
			assert err.msg().contains('CXER0274') || err.msg().contains('E_CAP_UNKNOWN'), 'load ${k}: ${err.msg()}'
		}
	}
}
