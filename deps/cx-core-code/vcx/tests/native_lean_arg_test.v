module main

import os
import testenv

// native_lean_arg_test.v — https://github.com/cx-home/cx-core-code/issues/371:
// native on (the default) ran the cx-platform/connector http walk ~2x slower
// than CX_NATIVE=0. A ready native call converts every argument to the shape
// its def signed on, and puts each converted value in the call's given map
// (NIn.give): the walk's c--is-map / c--items-of / c--http-continuation took the
// decoded page (200 records) and only handed it to a host call or another def,
// yet converted all of it at every call — 3.6 M values, 365 ms of a 1.06 s
// walk (CX_NATIVE_CALL_PROF). A map argument of more than native_lean_items
// values now signs opaque when the def generates on it: the call hands the very
// node on, nothing converted. A def that does not generate on the opaque shape
// (it reads the map natively) signs on the full shape as before, and an array,
// tuple or tree argument keeps its shape.
//   a — a def that hands a decoded 200-record page to another def converts no
//       more than 4 values a call (before: ~400), and answers as the walker
//   b — a def that sums an 8,000-int sequence natively still runs natively on
//       its full shape, and answers as the walker
// The native arm runs with CX_NATIVE_HOSTBOUND=0: the forwarder (one compare
// around a call through another def and a builtin) is host-bound, and since
// the host-bound refusal (native_hostbound_refuse_test.v) it makes no native
// unit at all — this test reads what a native call converts, so it keeps the
// call native.

const nla_page = '{"data":[{"id":"r1","n":1,"ok":true},{"id":"r2","n":2,"ok":true},{"id":"r3","n":3,"ok":true},{"id":"r4","n":4,"ok":true},{"id":"r5","n":5,"ok":true},{"id":"r6","n":6,"ok":true},{"id":"r7","n":7,"ok":true},{"id":"r8","n":8,"ok":true},{"id":"r9","n":9,"ok":true},{"id":"r10","n":10,"ok":true},{"id":"r11","n":11,"ok":true},{"id":"r12","n":12,"ok":true},{"id":"r13","n":13,"ok":true},{"id":"r14","n":14,"ok":true},{"id":"r15","n":15,"ok":true},{"id":"r16","n":16,"ok":true},{"id":"r17","n":17,"ok":true},{"id":"r18","n":18,"ok":true},{"id":"r19","n":19,"ok":true},{"id":"r20","n":20,"ok":true},{"id":"r21","n":21,"ok":true},{"id":"r22","n":22,"ok":true},{"id":"r23","n":23,"ok":true},{"id":"r24","n":24,"ok":true},{"id":"r25","n":25,"ok":true},{"id":"r26","n":26,"ok":true},{"id":"r27","n":27,"ok":true},{"id":"r28","n":28,"ok":true},{"id":"r29","n":29,"ok":true},{"id":"r30","n":30,"ok":true},{"id":"r31","n":31,"ok":true},{"id":"r32","n":32,"ok":true},{"id":"r33","n":33,"ok":true},{"id":"r34","n":34,"ok":true},{"id":"r35","n":35,"ok":true},{"id":"r36","n":36,"ok":true},{"id":"r37","n":37,"ok":true},{"id":"r38","n":38,"ok":true},{"id":"r39","n":39,"ok":true},{"id":"r40","n":40,"ok":true},{"id":"r41","n":41,"ok":true},{"id":"r42","n":42,"ok":true},{"id":"r43","n":43,"ok":true},{"id":"r44","n":44,"ok":true},{"id":"r45","n":45,"ok":true},{"id":"r46","n":46,"ok":true},{"id":"r47","n":47,"ok":true},{"id":"r48","n":48,"ok":true},{"id":"r49","n":49,"ok":true},{"id":"r50","n":50,"ok":true},{"id":"r51","n":51,"ok":true},{"id":"r52","n":52,"ok":true},{"id":"r53","n":53,"ok":true},{"id":"r54","n":54,"ok":true},{"id":"r55","n":55,"ok":true},{"id":"r56","n":56,"ok":true},{"id":"r57","n":57,"ok":true},{"id":"r58","n":58,"ok":true},{"id":"r59","n":59,"ok":true},{"id":"r60","n":60,"ok":true},{"id":"r61","n":61,"ok":true},{"id":"r62","n":62,"ok":true},{"id":"r63","n":63,"ok":true},{"id":"r64","n":64,"ok":true},{"id":"r65","n":65,"ok":true},{"id":"r66","n":66,"ok":true},{"id":"r67","n":67,"ok":true},{"id":"r68","n":68,"ok":true},{"id":"r69","n":69,"ok":true},{"id":"r70","n":70,"ok":true},{"id":"r71","n":71,"ok":true},{"id":"r72","n":72,"ok":true},{"id":"r73","n":73,"ok":true},{"id":"r74","n":74,"ok":true},{"id":"r75","n":75,"ok":true},{"id":"r76","n":76,"ok":true},{"id":"r77","n":77,"ok":true},{"id":"r78","n":78,"ok":true},{"id":"r79","n":79,"ok":true},{"id":"r80","n":80,"ok":true},{"id":"r81","n":81,"ok":true},{"id":"r82","n":82,"ok":true},{"id":"r83","n":83,"ok":true},{"id":"r84","n":84,"ok":true},{"id":"r85","n":85,"ok":true},{"id":"r86","n":86,"ok":true},{"id":"r87","n":87,"ok":true},{"id":"r88","n":88,"ok":true},{"id":"r89","n":89,"ok":true},{"id":"r90","n":90,"ok":true},{"id":"r91","n":91,"ok":true},{"id":"r92","n":92,"ok":true},{"id":"r93","n":93,"ok":true},{"id":"r94","n":94,"ok":true},{"id":"r95","n":95,"ok":true},{"id":"r96","n":96,"ok":true},{"id":"r97","n":97,"ok":true},{"id":"r98","n":98,"ok":true},{"id":"r99","n":99,"ok":true},{"id":"r100","n":100,"ok":true},{"id":"r101","n":101,"ok":true},{"id":"r102","n":102,"ok":true},{"id":"r103","n":103,"ok":true},{"id":"r104","n":104,"ok":true},{"id":"r105","n":105,"ok":true},{"id":"r106","n":106,"ok":true},{"id":"r107","n":107,"ok":true},{"id":"r108","n":108,"ok":true},{"id":"r109","n":109,"ok":true},{"id":"r110","n":110,"ok":true},{"id":"r111","n":111,"ok":true},{"id":"r112","n":112,"ok":true},{"id":"r113","n":113,"ok":true},{"id":"r114","n":114,"ok":true},{"id":"r115","n":115,"ok":true},{"id":"r116","n":116,"ok":true},{"id":"r117","n":117,"ok":true},{"id":"r118","n":118,"ok":true},{"id":"r119","n":119,"ok":true},{"id":"r120","n":120,"ok":true},{"id":"r121","n":121,"ok":true},{"id":"r122","n":122,"ok":true},{"id":"r123","n":123,"ok":true},{"id":"r124","n":124,"ok":true},{"id":"r125","n":125,"ok":true},{"id":"r126","n":126,"ok":true},{"id":"r127","n":127,"ok":true},{"id":"r128","n":128,"ok":true},{"id":"r129","n":129,"ok":true},{"id":"r130","n":130,"ok":true},{"id":"r131","n":131,"ok":true},{"id":"r132","n":132,"ok":true},{"id":"r133","n":133,"ok":true},{"id":"r134","n":134,"ok":true},{"id":"r135","n":135,"ok":true},{"id":"r136","n":136,"ok":true},{"id":"r137","n":137,"ok":true},{"id":"r138","n":138,"ok":true},{"id":"r139","n":139,"ok":true},{"id":"r140","n":140,"ok":true},{"id":"r141","n":141,"ok":true},{"id":"r142","n":142,"ok":true},{"id":"r143","n":143,"ok":true},{"id":"r144","n":144,"ok":true},{"id":"r145","n":145,"ok":true},{"id":"r146","n":146,"ok":true},{"id":"r147","n":147,"ok":true},{"id":"r148","n":148,"ok":true},{"id":"r149","n":149,"ok":true},{"id":"r150","n":150,"ok":true},{"id":"r151","n":151,"ok":true},{"id":"r152","n":152,"ok":true},{"id":"r153","n":153,"ok":true},{"id":"r154","n":154,"ok":true},{"id":"r155","n":155,"ok":true},{"id":"r156","n":156,"ok":true},{"id":"r157","n":157,"ok":true},{"id":"r158","n":158,"ok":true},{"id":"r159","n":159,"ok":true},{"id":"r160","n":160,"ok":true},{"id":"r161","n":161,"ok":true},{"id":"r162","n":162,"ok":true},{"id":"r163","n":163,"ok":true},{"id":"r164","n":164,"ok":true},{"id":"r165","n":165,"ok":true},{"id":"r166","n":166,"ok":true},{"id":"r167","n":167,"ok":true},{"id":"r168","n":168,"ok":true},{"id":"r169","n":169,"ok":true},{"id":"r170","n":170,"ok":true},{"id":"r171","n":171,"ok":true},{"id":"r172","n":172,"ok":true},{"id":"r173","n":173,"ok":true},{"id":"r174","n":174,"ok":true},{"id":"r175","n":175,"ok":true},{"id":"r176","n":176,"ok":true},{"id":"r177","n":177,"ok":true},{"id":"r178","n":178,"ok":true},{"id":"r179","n":179,"ok":true},{"id":"r180","n":180,"ok":true},{"id":"r181","n":181,"ok":true},{"id":"r182","n":182,"ok":true},{"id":"r183","n":183,"ok":true},{"id":"r184","n":184,"ok":true},{"id":"r185","n":185,"ok":true},{"id":"r186","n":186,"ok":true},{"id":"r187","n":187,"ok":true},{"id":"r188","n":188,"ok":true},{"id":"r189","n":189,"ok":true},{"id":"r190","n":190,"ok":true},{"id":"r191","n":191,"ok":true},{"id":"r192","n":192,"ok":true},{"id":"r193","n":193,"ok":true},{"id":"r194","n":194,"ok":true},{"id":"r195","n":195,"ok":true},{"id":"r196","n":196,"ok":true},{"id":"r197","n":197,"ok":true},{"id":"r198","n":198,"ok":true},{"id":"r199","n":199,"ok":true},{"id":"r200","n":200,"ok":true}]}'

const nla_forward = "[?lib 'cx-stdlib/json']
[?def json-kind (\$v) [\$string [\$kind-of \$v]]]
[?def is-map (\$v) [= [\$json-kind \$v] \"map\"]]
[?let [= \$page [\$json:parse '${nla_page}']]
  [?to-sequence [?for [in \$k [\$range 1 50]] [yield [\$is-map \$page]]]]]"

const nla_sum = '[?def tally (\$xs) [\$sum [?for [in \$x \$xs] [yield [* \$x 2]]]]]
[?let [= \$big [?to-sequence [\$range 1 8000]]] ([\$tally \$big], [\$tally \$big], [\$tally \$big], [\$tally \$big])]'

fn nla_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	path := os.join_path(os.temp_dir(), 'cx_nla_${os.getpid()}_${program.len}.cx')
	os.write_file(path, program) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	return os.execute('${env} ${os.quoted_path(cx)} --allow-read ${os.quoted_path(path)}')
}

// nla_prof — the calls and the values given, summed over the run's
// [ncall-prof …] lines (CX_NATIVE_CALL_PROF=1), and the output without them
fn nla_prof(out string) (u64, u64, string) {
	mut calls := u64(0)
	mut gives := u64(0)
	mut rest := out
	for {
		i := rest.index('[ncall-prof ') or { break }
		j := rest.index_after(']', i) or { break }
		line := rest[i..j + 1]
		for f in line.trim('[]').split(' ') {
			if f.starts_with('calls=') {
				calls += f.all_after('=').u64()
			} else if f.starts_with('gives=') {
				gives += f.all_after('=').u64()
			}
		}
		rest = rest[..i] + rest[j + 1..]
	}
	return calls, gives, rest.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
}

fn nla_native_env(tag string) ?string {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return none // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nla_home_${os.getpid()}_${tag}')
	os.mkdir_all(dir) or { panic(err) }
	return 'HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'.cache'))} CX_NATIVE=sync CX_NATIVE_CALL_PROF=1 CX_NATIVE_HOSTBOUND=0'
}

fn test_a_a_forwarded_page_is_not_converted_at_each_call() {
	walker := nla_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', nla_forward)
	assert walker.exit_code == 0, walker.output
	env := nla_native_env('a') or { return }
	nat := nla_run(env, nla_forward)
	assert nat.exit_code == 0, nat.output
	calls, gives, out := nla_prof(nat.output)
	println('nla a: ${calls} native calls gave ${gives} values')
	assert calls >= 40, 'a: the forwarder did not run natively (${calls} calls): ${nat.output}'
	assert gives <= 4 * calls, 'a: ${calls} native calls converted ${gives} values (${gives / calls} a call): the page was converted at every call'
	assert out == walker.output.trim_space(), 'a: native ${out} vs walker ${walker.output}'
}

fn test_b_a_def_that_reads_its_big_argument_keeps_its_native_shape() {
	walker := nla_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', nla_sum)
	assert walker.exit_code == 0, walker.output
	env := nla_native_env('b') or { return }
	nat := nla_run(env, nla_sum)
	assert nat.exit_code == 0, nat.output
	calls, _, out := nla_prof(nat.output)
	assert calls >= 1, 'b: the summing def ran no native call: ${nat.output}'
	assert out == walker.output.trim_space(), 'b: native ${out} vs walker ${walker.output}'
}
