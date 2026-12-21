module main

import os
import testenv

// native_doc_parse_test.v — documents made by `cx:parse` and written by
// `cx:canonical` stay in compiled and native code (cx-private#2048, family B
// of the effects design, cx-private#1934 issuecomment-6905965808: documents
// are opaque values carried by index). The store client builds every
// document it writes with [$cx:parse …] and prints its answer with
// [$cx:canonical …]; both are cx-stdlib/cx members, which the compiled tree
// and the native backend refused as a group (data as code reads the
// caller's frame), so a def that parsed a document bailed to the walker
// (`crun bail`) and its native caller went through the evaluator
// (`call_d mk through the evaluator (call_d cx:parse)`). parse, canonical,
// serialize and hash read their argument, never the frame.
// The defs write arm-cx.cx's forms: the cx-stdlib/cx members by their
// implicit `cx:` prefix (no [?lib]), and the ids read off the parsed
// documents as arm-cx.cx's load reads them ([?for [in $d $docs] [yield
// [$string $d@id]]]). Gaps on core main that arm-cx.cx's defs do not reach
// stay out (cx-private#2048): a bare hyphen module name ($str-join), a
// strings join in native code (family A), and [$first] / [$last] of a
// sequence of documents in the compiled tree.
// walker == compiled == native, with no bail and no evaluator call.

const doc_parse_program = '[?def mk (\$i) [\$cx:parse [?str "[doc id=d{\$i} lat=1.5 [status held] [title \x27amber basin\x27]]"]]]
[?def show (\$d) [\$cx:canonical \$d]]
[?def run (\$n) [?let [= \$ds [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield [\$mk \$i]]]]]
  ([\$count \$ds], [?to-sequence [?for [in \$d \$ds] [yield [\$string \$d@id]]]], [\$show [\$mk \$n]], [\$cx:hash [\$mk 1]])]]
[?to-sequence [?for [in \$k [\$range 1 6]] [yield [\$run [+ \$k 2]]]]]'

fn doc_parse_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(doc_parse_program)}')
}

fn doc_parse_answer(out string) string {
	return out.split_into_lines().filter(!it.starts_with('cx-')).join('\n')
}

fn test_a_parsed_document_stays_in_compiled_and_native_code() {
	walker := doc_parse_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains("(7, (d1, d2, d3, d4, d5, d6, d7), '[doc id=d7 lat=1.5\\n  [status held]\\n  [title amber basin]\\n]\\n'"), walker.output
	compiled := doc_parse_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	cbails := compiled.output.split_into_lines().filter(it.contains('crun bail')
		|| it.contains('cx-compiled: refused'))
	assert cbails.len == 0, 'the compiled tree left a parsing def to the walker: ${cbails}'
	assert doc_parse_answer(compiled.output) == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_ndp_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := doc_parse_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	nlines := native.output.split_into_lines()
	falls := nlines.filter(it.contains('crun bail') || it.contains('through the evaluator')
		|| it.contains('cx-native: refused'))
	assert falls.len == 0, 'a parsing def left native code: ${falls}'
	assert nlines.any(it.starts_with('cx-native: ran ')), 'no native function ran: ${native.output}'
	assert doc_parse_answer(native.output) == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
