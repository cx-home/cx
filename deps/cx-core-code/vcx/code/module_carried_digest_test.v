module code

// module_carried_digest_test.v — https://github.com/cx-home/cx-core-code/issues/268
// (a built executable's idle memory): a `cx build` executable's module is
// keyed by the digest its image carries, not by hashing its text again. The
// build hashes each carried text into the module's image
// (module_heads_image), and the executable's load_module hashed it a second
// time (module_source_digest: sha256 over the whole text) before it read the
// image — every byte of every carried module's text, doc forms and all, read
// at the start: all 8 of spectral-norm's payload pages (113 KB of module
// text, 128 KB resident) where its run reads the bodies of a few defs. The
// rows: a payload module loaded with its image hashes nothing and is keyed
// by the text's digest; without an image, with the switch off
// (CX_MODULE_CARRIED_DIGEST=0), or for a text that is not the payload's own
// bytes, the text is hashed as before.
import crypto.sha256
import cx

const mcd_pad = 200_000

// mcd_module is a module of about 200 KB: a comment, then one def; TAG makes
// each row's text its own (the parse cache is keyed by the digest)
fn mcd_module(tag string) string {
	mut sb := []u8{cap: mcd_pad + 200}
	sb << '[; ${tag} '.bytes()
	for sb.len < mcd_pad {
		sb << 'padding padding padding padding padding padding padding padding '.bytes()
	}
	sb << ']\n'.bytes()
	sb << '[?def twice scope=public (\$n) [* 2 \$n]]\n'.bytes()
	return sb.bytestr()
}

fn mcd_eval(src string) !(cx.Node, MatchEnv) {
	prog := cx.parse_program(src) or { return error('parse: ${err}') }
	mut env := new_env()
	out := eval(prog.body, mut env)!
	return out, env
}

// mcd_payload registers modules as a built executable's payload does (main.v,
// before the program runs); the answer undoes it
fn mcd_payload(modules map[string]string) fn () {
	set_bundled_modules(modules)
	return fn () {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
}

// mcd_with_image is the payload a build writes for 'big.cx': the text and its
// heads image
fn mcd_with_image(src string) map[string]string {
	img := module_heads_image('big.cx', src)
	assert img.len > 0, 'the text gives an image'
	return {
		'big.cx':                     src
		module_image_prefix + 'big.cx': img.bytestr()
	}
}

fn mcd_scope_keys(env MatchEnv) []string {
	mut st := env.state
	return st.module_table.module_scopes.keys()
}

fn test_a_carried_module_is_keyed_by_its_image_s_digest_and_its_text_is_not_hashed() {
	src := mcd_module('carried')
	restore := mcd_payload(mcd_with_image(src))
	defer {
		restore()
	}
	caps_set_all()
	d0 := g_module_digests
	out, env := mcd_eval("[?lib './big.cx' as=m]\n[\$m:twice 21]") or { panic('eval: ${err}') }
	d1 := g_module_digests
	assert out.int_value() == 42
	assert d1 == d0, "a built executable's load hashed its carried module's ${src.len}-byte text ${d1 - d0} time(s): its image carries the digest"
	want := sha256.sum256(src.bytes()).hex()
	assert want in mcd_scope_keys(env), "the module is keyed by its text's digest (the image's), as when the load hashed it"
}

fn test_a_carried_module_without_an_image_is_hashed() {
	src := mcd_module('no image')
	restore := mcd_payload({
		'big.cx': src
	})
	defer {
		restore()
	}
	caps_set_all()
	d0 := g_module_digests
	out, env := mcd_eval("[?lib './big.cx' as=m]\n[\$m:twice 21]") or { panic('eval: ${err}') }
	assert out.int_value() == 42
	assert g_module_digests > d0, 'a module with no image is hashed'
	assert sha256.sum256(src.bytes()).hex() in mcd_scope_keys(env)
}

fn test_the_switch_off_hashes_a_carried_module() {
	src := mcd_module('switch off')
	restore := mcd_payload(mcd_with_image(src))
	defer {
		restore()
		g_module_carried_digest_off = false
	}
	g_module_carried_digest_off = true
	caps_set_all()
	d0 := g_module_digests
	out, env := mcd_eval("[?lib './big.cx' as=m]\n[\$m:twice 21]") or { panic('eval: ${err}') }
	assert out.int_value() == 42
	assert g_module_digests > d0, 'CX_MODULE_CARRIED_DIGEST=0: the text is hashed, as before'
	assert sha256.sum256(src.bytes()).hex() in mcd_scope_keys(env)
}

fn test_a_text_that_is_not_the_payload_s_own_bytes_is_hashed() {
	src := mcd_module('a copy')
	restore := mcd_payload(mcd_with_image(src))
	defer {
		restore()
	}
	caps_set_all()
	// the same name, an equal text at another place: the image speaks for the
	// payload's bytes only
	copy := src.clone()
	if d := carried_digest_of('big.cx', copy) {
		assert false, 'a text elsewhere took the carried digest ${d}'
	}
	own := module_bundled_source('big.cx') or { '' }
	assert own.str == src.str, "the payload's text is the text registered"
	got := carried_digest_of('big.cx', own) or { '' }
	assert got == sha256.sum256(src.bytes()).hex(), "the payload's own text takes its image's digest"
}

fn carried_digest_of(name string, source string) ?string {
	return module_carried_digest(name, source)
}
