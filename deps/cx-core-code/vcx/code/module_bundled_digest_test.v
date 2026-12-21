module code

// module_bundled_digest_test.v — https://github.com/cx-home/cx-core-code/issues/456
// (connector 61's peak: the cx binary's own text made resident): a plain
// `cx` run's load of a bundled module hashed its whole text (sha256, every
// page of the embedded bytes) on every run, though the image cache beside it
// spared the parse — 1.31 MB of the binary's pages for connector + audit +
// journal. The rows: the second load of a bundled module in an executable
// whose image directory holds its digest hashes nothing and is keyed by the
// text's digest, as before; with the cache off, a kept file that is not this
// text's, or a text that is not the binary's own bytes, the text is hashed.
// A digest is kept under the content identity of the binary that holds the
// text, and never read by a binary of another: two builds at one path with one
// size and mtime whose texts differ but have one length share no digest, and
// so no image.
import crypto.sha256
import cx
import os

const mbd_name = 'cx-stdlib/strings'

fn mbd_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx-mbd-${tag}-${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	os.setenv('CX_MODULE_CACHE', d, true)
	os.unsetenv('CX_MODULE_IMAGE_CACHE')
	return d
}

fn mbd_load() []string {
	prog := cx.parse_program("[?lib '${mbd_name}' as=s]\n1") or { panic('parse: ${err}') }
	caps_set_all()
	mut env := new_env()
	eval(prog.body, mut env) or { panic('eval: ${err}') }
	mut st := env.state
	return st.module_table.module_scopes.keys()
}

fn mbd_src() string {
	return bundled_stdlib_source(mbd_name) or { panic('${mbd_name} is bundled') }
}

fn mbd_kept(d string) []string {
	return os.walk_ext(os.join_path(d, 'images'), '.digest')
}

fn test_a_bundled_module_s_second_load_hashes_no_text_and_keeps_the_text_s_digest() {
	d := mbd_dir('second')
	defer {
		os.rmdir_all(d) or {}
	}
	want := sha256.sum256(mbd_src().bytes()).hex()
	k1 := mbd_load()
	assert want in k1, 'the first load is keyed by the text digest'
	d0 := g_module_digests
	k2 := mbd_load()
	d1 := g_module_digests
	assert d1 == d0, 'a second load of the bundled ${mbd_src().len}-byte text hashed it ${d1 - d0} time(s): its digest is kept beside the image'
	assert want in k2, 'the second load is keyed by the text digest, as when it hashed the text'
	assert mbd_kept(d).len == 1, 'one digest kept: ${mbd_kept(d)}'
}

fn test_the_cache_off_hashes_the_bundled_text() {
	d := mbd_dir('off')
	defer {
		os.rmdir_all(d) or {}
		os.unsetenv('CX_MODULE_IMAGE_CACHE')
	}
	os.setenv('CX_MODULE_IMAGE_CACHE', '0', true)
	mbd_load()
	d0 := g_module_digests
	mbd_load()
	assert g_module_digests > d0, 'CX_MODULE_IMAGE_CACHE=0: the text is hashed, as before'
	assert mbd_kept(d).len == 0, 'nothing kept with the cache off'
}

fn test_a_kept_digest_that_is_not_this_text_s_is_not_used() {
	d := mbd_dir('bad')
	defer {
		os.rmdir_all(d) or {}
	}
	want := sha256.sum256(mbd_src().bytes()).hex()
	mbd_load()
	files := mbd_kept(d)
	assert files.len == 1
	for bad in ['${mbd_src().len + 1} ${want}', '${mbd_src().len} ${want[..63]}',
		'${mbd_src().len} ${want.to_upper()}', 'garbage'] {
		os.write_file(files[0], bad) or { panic(err) }
		d0 := g_module_digests
		keys := mbd_load()
		assert g_module_digests > d0, 'kept "${bad}": the text is hashed'
		assert want in keys, 'kept "${bad}": keyed by the text digest'
		assert (os.read_file(files[0]) or { '' }).ends_with(' ${mbd_src().len} ${want}'), 'written again'
	}
}

fn test_a_text_that_is_not_the_binary_s_own_bytes_is_hashed() {
	d := mbd_dir('copy')
	defer {
		os.rmdir_all(d) or {}
	}
	src := mbd_src()
	mbd_load()
	copy := src.clone()
	if _ := module_bundled_digest(mbd_name, copy) {
		assert false, 'a copy of the text is not the bundled bytes'
	}
	assert module_bundled_digest(mbd_name, src) or { '' } == sha256.sum256(src.bytes()).hex()
	if _ := module_bundled_digest('cx-stdlib/zzq-none', src) {
		assert false, 'a name with no bundled text'
	}
}

// the build before this one: same path, same size, same mtime in seconds,
// and a text of this name of the same length that differs in a byte. It kept
// its own text's digest in the directory the two builds share; this build
// must hash its text, and key its module (and its image) by that.
fn test_two_texts_of_one_length_under_one_path_size_and_mtime_share_no_digest() {
	d := mbd_dir('twobuilds')
	defer {
		os.rmdir_all(d) or {}
		g_module_image_id_test = ''
	}
	src := mbd_src()
	want := sha256.sum256(src.bytes()).hex()
	mut older := src.bytes()
	older[older.len / 2] = if older[older.len / 2] == `a` { `b` } else { `a` }
	assert older.len == src.len
	theirs := sha256.sum256(older).hex()
	g_module_image_id_test = '0123456789abcdef0123456789abcdef'
	mbd_load()
	files := mbd_kept(d)
	assert files.len == 1
	kept := os.read_file(files[0]) or { panic(err) }
	assert kept.ends_with(want)
	// what the older build kept, in the file both builds read
	os.write_file(files[0], kept.replace(want, theirs)) or { panic(err) }
	g_module_image_id_test = 'fedcba9876543210fedcba9876543210'
	d0 := g_module_digests
	keys := mbd_load()
	assert theirs !in keys, 'the older build\'s digest named this build\'s module: its image would be decoded for the other text'
	assert want in keys, 'keyed by this text\'s digest'
	assert g_module_digests > d0, 'this build hashed its text'
	assert (os.read_file(files[0]) or { '' }) == 'fedcba9876543210fedcba9876543210 ${src.len} ${want}', 'kept again under this build'
	// and the older build, run again, reads its own text's digest, not this one's
	g_module_image_id_test = '0123456789abcdef0123456789abcdef'
	d1 := g_module_digests
	mbd_load()
	assert g_module_digests > d1, 'a digest kept under another identity is never read'
}

fn test_the_image_id_is_the_binary_s_own_and_no_other_address_s() {
	d := mbd_dir('noid')
	defer {
		os.rmdir_all(d) or {}
	}
	src := mbd_src()
	id := module_image_id(src.str)
	$if macos {
		assert id.len == 32, 'the cx test binary carries an LC_UUID: "${id}"'
	} $else {
		// an ELF link without --build-id has none: then nothing is kept
		assert id == '' || id.len >= 16, 'a build-id of 8 bytes or more: "${id}"'
	}
	assert module_image_id(unsafe { nil }) == ''
	mut stack := 0
	assert module_image_id(&stack) == '', 'a stack address lies in no image'
	assert module_image_id(src.clone().str) == '', 'a heap address lies in no image'
}
