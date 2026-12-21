module main

import os

// version_stamp_printer_test.v — D91a (#1591 item K14), fixture first.
//
// `cx --version`'s `commit` line moves to naming the tree the binary was
// BUILT FROM (a front door's HEAD, when one drives this Makefile), and a new
// `core` line beside `V fork` keeps naming THIS repository's own HEAD so it
// stays visible from a front-door binary. This lane BUILDS NOTHING — no
// `make build-vcx`, no V compile of the CLI — because both halves of the
// claim are checkable without one:
//
//   - the PRINTER'S SHAPE (vcx/cmd/main.v: the `core` line exists and sits
//     directly after `commit`, before `V fork`) is read as plain source text;
//   - the MAKEFILE'S DERIVATION (CX_COMMIT / CX_CORE_COMMIT) is read through
//     `make print-<VAR>` — vcx/Makefile's print-% goal, which echoes one
//     variable and is explicitly a member of CX_V_FREE_GOALS / NONBUILD_GOALS
//     (it "reads a derived build variable without building anything").
//
// Standalone (no CX_STAMP_ROOT passed — this repository's own checkout, the
// shape every `v test` runs in), CX_STAMP_ROOT defaults to $(CURDIR)/.. same
// as it always has, so CX_COMMIT and the new CX_CORE_COMMIT must agree: both
// name this checkout's own HEAD.

// repo_root resolves this checkout's root CWD-independently, the same
// @VMODROOT idiom testenv.front_door_root() documents (this file does not
// import testenv to keep this lane free of that module's own prerequisites —
// it needs nothing from it).
fn repo_root() string {
	return os.dir(@VMODROOT)
}

// make_print shells out to vcx/Makefile's print-% goal (a member of
// CX_V_FREE_GOALS / NONBUILD_GOALS: it echoes one derived variable and
// builds nothing). `2>/dev/null` drops the Makefile's own advisory
// `*** …NOT FOUND…` warning lines (a V-less clone still resolves CX_COMMIT /
// CX_CORE_COMMIT — they are plain git reads — but warns that the rest of the
// build would degrade); only the echoed value belongs on stdout.
fn make_print(var string) string {
	vcx_dir := os.join_path(repo_root(), 'vcx')
	r := os.execute('make -s --no-print-directory -C ${vcx_dir} print-${var} 2>/dev/null')
	assert r.exit_code == 0, 'make print-${var} must exit 0 (builds nothing): ${r.output}'
	return r.output.trim_space()
}

fn git_head_stamp(root string) string {
	rev := os.execute('git -C ${root} rev-parse --short=10 HEAD')
	assert rev.exit_code == 0, 'git rev-parse must succeed in ${root}: ${rev.output}'
	mut stamp := rev.output.trim_space()
	dirty := os.execute('git -C ${root} status --porcelain --untracked-files=no')
	if dirty.output.trim_space() != '' {
		stamp += '-dirty'
	}
	return stamp
}

// test_version_printer_prints_a_core_line_after_commit reads vcx/cmd/main.v's
// own source — no compile — for print_version()'s three fixed lines and
// their order. Red before D91a: `core_i` is -1 (the line does not exist yet).
fn test_version_printer_prints_a_core_line_after_commit() {
	path := os.join_path(repo_root(), 'vcx/cmd/main.v')
	src := os.read_file(path) or { panic('cannot read ${path}: ${err}') }
	lines := src.split_into_lines()
	mut commit_i := -1
	mut core_i := -1
	mut vfork_i := -1
	for i, l in lines {
		if l.contains("println('  commit   \${cx_commit}')") {
			commit_i = i
		}
		if l.contains("println('  core     \${cx_core_commit}')") {
			core_i = i
		}
		if l.contains('  V fork   \${cx_vfork}') && l.contains('println') {
			vfork_i = i
		}
	}
	assert commit_i != -1, 'print_version must still print the commit line'
	assert vfork_i != -1, 'print_version must still print the V fork line'
	assert core_i != -1, 'print_version must print a core line (D91a, #1591 item K14)'
	assert core_i == commit_i + 1, 'the core line must sit directly after commit (D91a); commit@${commit_i} core@${core_i}'
	assert core_i < vfork_i, 'the core line must print before V fork; core@${core_i} vfork@${vfork_i}'
}

// test_makefile_stamps_commit_from_the_stamp_root: standalone, CX_STAMP_ROOT
// defaults to $(CURDIR)/.. — this checkout's own HEAD, same as CX_COMMIT
// always named. `make print-CX_COMMIT` derives it without building; the
// independent `git` read against the same root must agree.
fn test_makefile_stamps_commit_from_the_stamp_root() {
	root := repo_root()
	want := git_head_stamp(root)
	got := make_print('CX_COMMIT')
	assert got == want, 'CX_COMMIT must name the stamp root HEAD; got "${got}" want "${want}"'
}

// test_makefile_stamps_a_core_commit_unconditionally: CX_CORE_COMMIT always
// names this checkout's own HEAD, never CX_STAMP_ROOT — red before D91a
// (print-CX_CORE_COMMIT prints empty, since the variable does not exist yet).
fn test_makefile_stamps_a_core_commit_unconditionally() {
	root := repo_root()
	want := git_head_stamp(root)
	got := make_print('CX_CORE_COMMIT')
	assert got == want, 'CX_CORE_COMMIT must always name this checkout its own HEAD; got "${got}" want "${want}"'
}

// test_stamp_root_and_core_commit_agree_standalone: the D91a rule's own
// consequence — with no front door above it, `commit` and `core` must be the
// SAME value (both read $(CURDIR)/..), so a standalone `cx --version` does
// not print two different shas for one checkout.
fn test_stamp_root_and_core_commit_agree_standalone() {
	commit := make_print('CX_COMMIT')
	core_commit := make_print('CX_CORE_COMMIT')
	assert commit == core_commit, 'standalone (no CX_STAMP_ROOT override), CX_COMMIT and CX_CORE_COMMIT must agree; got commit="${commit}" core="${core_commit}"'
}

// ── CX_RELEASE reads the tag on the stamp root (cx-core-code#356) ────────────
//
// The release tag is made on the tree `commit` names — the stamp root. A front
// door driving this Makefile passes its own root as CX_STAMP_ROOT, and its
// annotated `v<VERSION>` tag must be the one that makes the build the release;
// a tag on this checkout must not be needed, and must not be consulted.
//
// The stamp root below is a throwaway git repository shaped like a front door:
// a VERSION file and one commit. Its VERSION (9.87.65) names a tag no real
// checkout carries, so nothing outside the fixture can vouch for it.

const fixture_version = '9.87.65'

fn sh(cmd string) string {
	r := os.execute(cmd)
	assert r.exit_code == 0, '`${cmd}` must exit 0: ${r.output}'
	return r.output.trim_space()
}

fn fixture_git(root string, args string) string {
	return sh('git -C ${os.quoted_path(root)} -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false -c tag.gpgsign=false ${args}')
}

// front_door_fixture makes the stamp root: `git init`, VERSION, one commit.
fn front_door_fixture(name string) string {
	root := os.join_path(os.vtmp_dir(), 'cx_stamp_root_${name}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic('cannot make ${root}: ${err}') }
	os.write_file(os.join_path(root, 'VERSION'), fixture_version + '\n') or {
		panic('cannot write VERSION: ${err}')
	}
	sh('git init -q ${os.quoted_path(root)}')
	fixture_git(root, 'add VERSION')
	fixture_git(root, 'commit -q -m fixture')
	return root
}

// make_print_at reads one derived variable the way a front door asks for it:
// its own root as CX_STAMP_ROOT and as DEPS_THIRD_PARTY_PATH (where VERSION is
// read from).
fn make_print_at(stamp_root string, var string) string {
	vcx_dir := os.join_path(repo_root(), 'vcx')
	q := os.quoted_path(stamp_root)
	roots := 'CX_STAMP_ROOT=${q} DEPS_THIRD_PARTY_PATH=${q}'
	r := os.execute('make -s --no-print-directory -C ${vcx_dir} ${roots} print-${var} 2>/dev/null')
	assert r.exit_code == 0, 'make print-${var} must exit 0 (builds nothing): ${r.output}'
	return r.output.trim_space().all_after_last('\n')
}

// test_release_state_reads_the_tag_on_the_stamp_root: the four states of one
// stamp root, in order — untagged, annotated tag at HEAD, tracked edit, clean
// again. Red before #356's fix: the tagged stamp root reads `dev`, because the
// probe looked at this checkout, which has no v9.87.65 tag.
fn test_release_state_reads_the_tag_on_the_stamp_root() {
	root := front_door_fixture('tagged')
	defer {
		os.rmdir_all(root) or {}
	}
	assert make_print_at(root, 'CX_VERSION') == fixture_version, 'the fixture VERSION must be the one read'
	assert make_print_at(root, 'CX_COMMIT') == git_head_stamp(root), 'CX_COMMIT must name the fixture HEAD'
	assert make_print_at(root, 'CX_RELEASE') == 'dev', 'an untagged stamp root is a dev build'

	fixture_git(root, 'tag -a v${fixture_version} -m fixture')
	assert make_print_at(root, 'CX_RELEASE') == 'release', 'a clean stamp root at its annotated v${fixture_version} tag is the release (cx-core-code#356)'

	os.write_file(os.join_path(root, 'VERSION'), fixture_version + '\n\n') or { panic(err) }
	assert make_print_at(root, 'CX_RELEASE') == 'dev', 'a tracked edit on the tagged stamp root is a dev build'
	fixture_git(root, 'checkout -q -- VERSION')
	assert make_print_at(root, 'CX_RELEASE') == 'release', 'the clean tagged stamp root reads release again'
}

// test_release_state_needs_the_annotated_tag_at_head: what must NOT vouch for a
// stamp root — a lightweight tag of the right name, an annotated tag of another
// version, and the right annotated tag once HEAD has moved past it.
fn test_release_state_needs_the_annotated_tag_at_head() {
	root := front_door_fixture('untagged')
	defer {
		os.rmdir_all(root) or {}
	}
	fixture_git(root, 'tag v${fixture_version}')
	assert make_print_at(root, 'CX_RELEASE') == 'dev', 'a lightweight tag is not the release tag'
	fixture_git(root, 'tag -d v${fixture_version}')

	fixture_git(root, 'tag -a v9.87.64 -m fixture')
	assert make_print_at(root, 'CX_RELEASE') == 'dev', 'the tag of another version does not vouch for this one'

	fixture_git(root, 'tag -a v${fixture_version} -m fixture')
	assert make_print_at(root, 'CX_RELEASE') == 'release', 'control: the annotated tag at HEAD reads release'
	fixture_git(root, 'commit -q --allow-empty -m next')
	assert make_print_at(root, 'CX_RELEASE') == 'dev', 'a commit past the tag is a dev build'
}

// test_release_state_ignores_a_tag_on_this_checkout: the converse — the core
// checkout's own tags do not make a front-door build the release. The stamp
// root here takes THIS checkout's VERSION, so if this checkout happens to sit
// at its own release tag, the untagged stamp root must still read `dev`.
fn test_release_state_ignores_a_tag_on_this_checkout() {
	root := front_door_fixture('converse')
	defer {
		os.rmdir_all(root) or {}
	}
	core_version := make_print('CX_VERSION')
	os.write_file(os.join_path(root, 'VERSION'), core_version + '\n') or { panic(err) }
	fixture_git(root, 'commit -q -m version VERSION')
	assert make_print_at(root, 'CX_VERSION') == core_version
	assert make_print_at(root, 'CX_RELEASE') == 'dev', 'an untagged stamp root is a dev build whatever this checkout is tagged'
}

// ── CX_EMBED_REPOS: the repository of every embedded module (cx-private#2166) ──
//
// A cx embeds the text of each bundled module from the deps/ checkouts it was
// built against, and `cx version --embedded` names each module's repository
// at the sha it was built from — stamped, so a copied binary still names it
// (https://github.com/cx-home/cx-private/issues/2166). The Makefile derives
// the stamp from DEPS_ROOT_PATH: one `<repo>@<short sha>[-dirty]` per git
// checkout under it, comma-joined, in directory order. The fixture is a
// throwaway deps root of two repositories, one with a tracked edit.
fn test_makefile_stamps_each_deps_checkout_as_repo_at_sha() {
	deps := os.join_path(os.vtmp_dir(), 'cx_embed_repos_${os.getpid()}')
	os.rmdir_all(deps) or {}
	defer {
		os.rmdir_all(deps) or {}
	}
	for name in ['cx-repo-a', 'cx-repo-b'] {
		root := os.join_path(deps, name)
		os.mkdir_all(root) or { panic(err) }
		os.write_file(os.join_path(root, 'm.cx'), '[x 1]\n') or { panic(err) }
		sh('git init -q ${os.quoted_path(root)}')
		fixture_git(root, 'add m.cx')
		fixture_git(root, 'commit -q -m fixture')
	}
	os.mkdir_all(os.join_path(deps, 'not-a-repo')) or { panic(err) }
	b := os.join_path(deps, 'cx-repo-b')
	os.write_file(os.join_path(b, 'm.cx'), '[x 2]\n') or { panic(err) }
	a_sha := fixture_git(os.join_path(deps, 'cx-repo-a'), 'rev-parse --short=10 HEAD')
	b_sha := fixture_git(b, 'rev-parse --short=10 HEAD')
	vcx_dir := os.join_path(repo_root(), 'vcx')
	r := os.execute('make -s --no-print-directory -C ${vcx_dir} DEPS_ROOT_PATH=${os.quoted_path(deps)} print-CX_EMBED_REPOS 2>/dev/null')
	assert r.exit_code == 0, 'make print-CX_EMBED_REPOS must exit 0 (builds nothing): ${r.output}'
	got := r.output.trim_space().all_after_last('\n')
	assert got == 'cx-repo-a@${a_sha},cx-repo-b@${b_sha}-dirty', 'CX_EMBED_REPOS names each checkout at its HEAD, -dirty on a tracked edit, and skips a directory that is no repository; got "${got}"'
}

// test_version_defines_carry_the_embed_stamp: the cx builds read the stamp
// through VERSION_DEFINES (every cx recipe carries it), and the build ids that
// decide a relink carry it too — a deps checkout that moved to another sha
// must not leave a binary naming the old one.
fn test_version_defines_carry_the_embed_stamp() {
	path := os.join_path(repo_root(), 'vcx/Makefile')
	src := os.read_file(path) or { panic('cannot read ${path}: ${err}') }
	mut defines := ''
	mut cli_id := ''
	mut profile_id := ''
	for l in src.split_into_lines() {
		if l.starts_with('VERSION_DEFINES ') {
			defines = l
		}
		if l.starts_with('CLI_BUILD_ID ') {
			cli_id = l
		}
		if l.starts_with('PROFILE_CLI_BUILD_ID ') {
			profile_id = l
		}
	}
	for v in ['CX_EMBED_REPOS', 'CX_EMBED_OWNERS'] {
		assert defines.contains('-d ${v.to_lower()}=\$(${v})'), 'VERSION_DEFINES must stamp ${v.to_lower()}: ${defines}'
		assert cli_id.contains('\$(${v})'), 'CLI_BUILD_ID must carry ${v}: ${cli_id}'
		assert profile_id.contains('\$(${v})'), 'PROFILE_CLI_BUILD_ID must carry ${v}: ${profile_id}'
	}
}

// test_makefile_stamps_the_repository_of_each_embedded_module: a product
// embeds its module by a path relative to its own V module
// (`$embed_file('../../stdlib/store.cx')`), which names no repository, and V
// keeps no absolute path of an embedded file. So the build stamps the owner of
// every registered embed: CX_EMBED_OWNERS = `<module>:<repo>`, comma-joined
// and sorted, read off each `register_bundled_embed('<module>',
// $embed_file('<path>'))` site under DEPS_ROOT_PATH/*/vcx and
// DEPS_EXTRA_VPATH (the front door's own registrations): the repository is the
// `deps/<repo>/` the embed path names, else the deps checkout the registering
// file lies in. A test file's registration is not a build's.
fn test_makefile_stamps_the_repository_of_each_embedded_module() {
	root := os.join_path(os.vtmp_dir(), 'cx_embed_owners_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	deps := os.join_path(root, 'deps')
	prod := os.join_path(deps, 'cx-repo-a', 'vcx', 'a')
	front := os.join_path(root, 'vcx', 'ps')
	os.mkdir_all(prod) or { panic(err) }
	os.mkdir_all(front) or { panic(err) }
	os.write_file(os.join_path(prod, 'bundled_sources.v'), "module a\n\nfn init() {\n\tcode.register_bundled_embed('cx-platform/alpha', \$embed_file('../../stdlib/alpha.cx')) or {\n\t\tpanic(err)\n\t}\n}\n") or {
		panic(err)
	}
	os.write_file(os.join_path(prod, 'bundled_sources_test.v'), "module a\n\nfn test_x() {\n\tcode.register_bundled_embed('cx-platform/fixture', \$embed_file('../../stdlib/x.cx')) or {}\n}\n") or {
		panic(err)
	}
	os.write_file(os.join_path(front, 'platform_sources.v'), "module ps\n\nfn init() {\n\t\tcode.register_bundled_embed('cx-platform/beta', \$embed_file('../../deps/cx-repo-b/stdlib/beta.cx')) or { panic(err) }\n}\n") or {
		panic(err)
	}
	vcx_dir := os.join_path(repo_root(), 'vcx')
	r := os.execute('make -s --no-print-directory -C ${vcx_dir} DEPS_ROOT_PATH=${os.quoted_path(deps)} DEPS_EXTRA_VPATH=${os.quoted_path(os.join_path(root, 'vcx'))} print-CX_EMBED_OWNERS 2>/dev/null')
	assert r.exit_code == 0, 'make print-CX_EMBED_OWNERS must exit 0 (builds nothing): ${r.output}'
	got := r.output.trim_space().all_after_last('\n')
	assert got == 'cx-platform/alpha:cx-repo-a,cx-platform/beta:cx-repo-b', 'CX_EMBED_OWNERS names the checkout a product embeds from and the deps/<repo> a front door embeds; no test registration; got "${got}"'
}

// ── The V compiler's stamp on the `V fork` line (cx-core-code#409) ──────────
//
// cx-private#2175's guard writes third_party/v/vstamp beside the pinned V
// compiler: `src <sha256 of the compiler source manifest>`, `bin <sha256 of the
// binary>`, `rev <sha>`. The Makefile reads it next to CX_VFORK and stamps the
// first 12 hex characters of `src` and `bin` into the CLI, so `cx --version`
// names the compiler that built it (cx-home/v#120: a day of readings on a cx
// built by a stale compiler binary, and nothing in the binary said so).
//
// A stamp names a compiler only when its `bin` IS the sha256 of the compiler
// in use ($(V)); a missing stamp, a malformed one, or one left beside another
// binary all read `none`.
//
// Build-free like the rest of this file: a fixture directory holds a stand-in
// compiler file and a stamp, and `make print-<VAR>` is asked with
// CX_VSTAMP_FILE and V pointed at them.

const stamp_src_a = 'e6fd6775273d09f1aee0ac4fa1244f34cb360133f9d3c9376db3c559e65f68ea'
const stamp_src_b = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'

fn sha256_of(path string) string {
	out := sh('(shasum -a 256 ${os.quoted_path(path)} 2>/dev/null || sha256sum ${os.quoted_path(path)}) | cut -d" " -f1')
	assert out.len == 64, 'sha256 of ${path} must be 64 hex: "${out}"'
	return out
}

// compiler_fixture makes a directory with a stand-in compiler file `v`.
fn compiler_fixture(name string) string {
	dir := os.join_path(os.vtmp_dir(), 'cx_vstamp_${name}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic('cannot make ${dir}: ${err}') }
	os.write_file(os.join_path(dir, 'v'), 'stand-in compiler ${name}\n') or { panic(err) }
	return dir
}

fn write_stamp(dir string, src string, bin string) {
	os.write_file(os.join_path(dir, 'vstamp'), 'src ${src}\nbin ${bin}\nrev 92a1f7d2e8\n') or {
		panic(err)
	}
}

// make_print_stamped reads one derived variable with the stamp file and the
// compiler taken from the fixture directory.
fn make_print_stamped(dir string, var string) string {
	vcx_dir := os.join_path(repo_root(), 'vcx')
	stamp := os.quoted_path(os.join_path(dir, 'vstamp'))
	v := os.quoted_path(os.join_path(dir, 'v'))
	r := os.execute('make -s --no-print-directory -C ${vcx_dir} CX_VSTAMP_FILE=${stamp} V=${v} print-${var} 2>/dev/null')
	assert r.exit_code == 0, 'make print-${var} must exit 0 (builds nothing): ${r.output}'
	return r.output.trim_space().all_after_last('\n')
}

// test_makefile_reads_the_compiler_stamp: a stamp whose `bin` is the sha256 of
// the compiler in use gives the first 12 hex of its `src` and `bin`. Red before
// cx-core-code#409: both variables print empty.
fn test_makefile_reads_the_compiler_stamp() {
	dir := compiler_fixture('stamped')
	defer {
		os.rmdir_all(dir) or {}
	}
	bin := sha256_of(os.join_path(dir, 'v'))
	write_stamp(dir, stamp_src_a, bin)
	assert make_print_stamped(dir, 'CX_VSTAMP_SRC') == stamp_src_a[..12], 'CX_VSTAMP_SRC must be the first 12 hex of the stamp src line'
	assert make_print_stamped(dir, 'CX_VSTAMP_BIN') == bin[..12], 'CX_VSTAMP_BIN must be the first 12 hex of the stamp bin line'
}

// test_makefile_reads_none_without_a_stamp: no stamp file — both read `none`.
fn test_makefile_reads_none_without_a_stamp() {
	dir := compiler_fixture('nostamp')
	defer {
		os.rmdir_all(dir) or {}
	}
	assert make_print_stamped(dir, 'CX_VSTAMP_SRC') == 'none', 'no stamp file must read none'
	assert make_print_stamped(dir, 'CX_VSTAMP_BIN') == 'none', 'no stamp file must read none'
}

// test_makefile_reads_none_for_a_stamp_of_another_binary: a stamp left beside a
// compiler it does not describe (rebuilt by hand, or another V given), and a
// stamp whose lines are not 64 hex, name no compiler.
fn test_makefile_reads_none_for_a_stamp_of_another_binary() {
	dir := compiler_fixture('stale')
	defer {
		os.rmdir_all(dir) or {}
	}
	write_stamp(dir, stamp_src_a, stamp_src_b)
	assert make_print_stamped(dir, 'CX_VSTAMP_SRC') == 'none', 'a stamp whose bin is not the compiler in use must read none'
	assert make_print_stamped(dir, 'CX_VSTAMP_BIN') == 'none', 'a stamp whose bin is not the compiler in use must read none'

	bin := sha256_of(os.join_path(dir, 'v'))
	write_stamp(dir, 'e6fd6775273d', bin)
	assert make_print_stamped(dir, 'CX_VSTAMP_SRC') == 'none', 'a stamp whose src is not 64 hex must read none'
	assert make_print_stamped(dir, 'CX_VSTAMP_BIN') == 'none', 'a stamp whose src is not 64 hex must read none'
}

// test_compiler_stamp_is_stamped_and_in_the_cli_build_ids: the CLI is compiled
// with both values, and they are part of every CLI build identity, so a cx (or
// a link kit) built by another compiler binary is rebuilt, not reused.
fn test_compiler_stamp_is_stamped_and_in_the_cli_build_ids() {
	dir := compiler_fixture('ids')
	defer {
		os.rmdir_all(dir) or {}
	}
	bin := sha256_of(os.join_path(dir, 'v'))
	write_stamp(dir, stamp_src_a, bin)
	defines := make_print_stamped(dir, 'VERSION_DEFINES')
	assert defines.contains('-d cx_vstamp_src=${stamp_src_a[..12]}'), 'VERSION_DEFINES must carry cx_vstamp_src: ${defines}'
	assert defines.contains('-d cx_vstamp_bin=${bin[..12]}'), 'VERSION_DEFINES must carry cx_vstamp_bin: ${defines}'
	lib_defines := make_print_stamped(dir, 'LIB_VERSION_DEFINES')
	assert !lib_defines.contains('cx_vstamp'), 'the library carries no provenance lines: ${lib_defines}'

	for id in ['CLI_BUILD_ID', 'CLI_KIT_BUILD_ID', 'CLI_DEV_BUILD_ID', 'CLI_CLI_BUILD_ID',
		'CLI_EMBED_BUILD_ID', 'CLI_DATA_BUILD_ID'] {
		a := make_print_stamped(dir, id)
		assert a.contains('|${stamp_src_a[..12]}|${bin[..12]}|'), '${id} must carry the compiler stamp: ${a}'
	}
	stamped_id := make_print_stamped(dir, 'CLI_BUILD_ID')
	write_stamp(dir, stamp_src_b, bin)
	other_id := make_print_stamped(dir, 'CLI_BUILD_ID')
	assert stamped_id != other_id, 'CLI_BUILD_ID must differ between two compiler stamps'
	os.rm(os.join_path(dir, 'vstamp')) or { panic(err) }
	assert make_print_stamped(dir, 'CLI_BUILD_ID').contains('|none|none|'), 'CLI_BUILD_ID without a stamp carries none|none'

	// The field rosters name every value, one for one.
	for pair in [['CLI_BUILD_ID', 'CLI_BUILD_ID_FIELDS'],
		['CLI_KIT_BUILD_ID', 'CLI_KIT_BUILD_ID_FIELDS'],
		['CLI_DEV_BUILD_ID', 'CLI_DEV_BUILD_ID_FIELDS']] {
		id := make_print_stamped(dir, pair[0])
		fields := make_print_stamped(dir, pair[1])
		assert fields.contains('|CX_VSTAMP_SRC|CX_VSTAMP_BIN|'), '${pair[1]} must name the stamp fields: ${fields}'
		assert id.split('|').len == fields.split('|').len, '${pair[1]} must name every ${pair[0]} value: ${id.split('|').len} values, ${fields.split('|').len} names'
	}
	assert make_print_stamped(dir, 'PROFILE_CLI_BUILD_ID_FIELDS').contains('|CX_VSTAMP_SRC|CX_VSTAMP_BIN|'), 'PROFILE_CLI_BUILD_ID_FIELDS must name the stamp fields'
}

// test_version_printer_names_the_compiler_on_the_v_fork_line reads
// vcx/cmd/main.v's own source: both defines default to `none`, and the V fork
// line prints the compiler part after the gitlink sha.
fn test_version_printer_names_the_compiler_on_the_v_fork_line() {
	path := os.join_path(repo_root(), 'vcx/cmd/main.v')
	src := os.read_file(path) or { panic('cannot read ${path}: ${err}') }
	assert src.contains("const cx_vstamp_src = \$d('cx_vstamp_src', 'none')"), 'main.v must read -d cx_vstamp_src, default none'
	assert src.contains("const cx_vstamp_bin = \$d('cx_vstamp_bin', 'none')"), 'main.v must read -d cx_vstamp_bin, default none'
	assert src.contains("println('  V fork   \${cx_vfork} (\${compiler_stamp(cx_vstamp_src, cx_vstamp_bin)})')"), 'the V fork line must print the compiler stamp'
	assert src.contains("return 'compiler src \${src} bin \${bin}'"), 'a stamped build prints compiler src <12> bin <12>'
	assert src.contains("return 'compiler none'"), 'a build with no stamp prints compiler none'
}
