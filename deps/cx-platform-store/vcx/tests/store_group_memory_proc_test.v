module main

import code
import encoding.hex
import os
import testenv
import time

// cx-platform-store#87 — a store daemon's resident memory under an
// append-only writer. One to three `cx store-serve` daemons on this box (group
// g, direct peer urls), one writer appending [like i=wN] one at a time; every
// M87_STEP acknowledged entries each daemon's RSS is sampled.
//
// Off unless M87_PROC is set. M87_VOTERS (1 or 3), M87_ENTRIES, M87_STEP,
// M87_OUT (the samples file), M87_CX (the cx build the daemons and the writer
// run; else the front door's test build).

const mp_seeds = ['9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
	'4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
	'c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7']
const mp_client_seed = '1111111111111111111111111111111111111111111111111111111111111111'

struct MpDaemon {
	id    int
	hport int
	xport int
	dir   string
mut:
	pid int
}

fn mp_cx() string {
	b := os.getenv('M87_CX')
	return if b != '' { b } else { testenv.cx_bin() }
}

fn mp_env_int(k string, d int) int {
	v := os.getenv(k)
	return if v == '' { d } else { v.int() }
}

fn mp_rss(pid int) int {
	return os.execute('ps -o rss= -p ${pid}').output.trim_space().int()
}

fn mp_leader(ds []MpDaemon) int {
	mut best := 0
	mut best_term := -1
	for d in ds {
		log := os.read_file('${d.dir}/serve.log') or { continue }
		for l in log.split_into_lines() {
			if l.contains('leads group g in term ') {
				t := l.all_after('in term ').int()
				if t > best_term {
					best_term = t
					best = d.id
				}
			}
		}
	}
	return best
}

// the live heap after the daemon's last collection (VGC_GCTRACE=1's marked=, MB)
fn mp_marked(d MpDaemon) string {
	r := os.execute('grep "^\\[gc " ${d.dir}/serve.log | tail -1')
	return r.output.all_after('marked=').all_before('MB')
}

fn mp_count(path string) int {
	return os.execute('wc -l < ${path}').output.trim_space().int()
}

fn test_daemon_memory_under_an_append_only_writer() {
	if os.getenv('M87_PROC') == '' {
		return
	}
	nv := mp_env_int('M87_VOTERS', 1)
	total := mp_env_int('M87_ENTRIES', 100000)
	step := mp_env_int('M87_STEP', 10000)
	out := os.getenv('M87_OUT')
	assert out != ''
	// M87_REUSE=<root>: restart the daemons of an earlier run on their volumes (the kind upgrade restarted every pod on its own)
	reuse := os.getenv('M87_REUSE')
	root := if reuse != '' { reuse } else { os.join_path(os.temp_dir(), 'cx_m87_${os.getpid()}') }
	os.mkdir_all(root) or { panic(err) }
	mut dids := []string{}
	for i, s in mp_seeds {
		dids << code.did_key_from_seed(hex.decode(s) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', s, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', mp_client_seed, true)
	cdid := code.did_key_from_seed(hex.decode(mp_client_seed) or { panic(err) }) or { panic(err) }
	base := if reuse != '' {
		(os.read_file(os.join_path(root, 'n1', 'serve.cx')) or { panic(err) }).all_after('bind addr="127.0.0.1:').all_before('"').int()
	} else {
		42000 + (os.getpid() % 500) * 8
	}
	mut ds := []MpDaemon{}
	for i in 0 .. nv {
		ds << MpDaemon{
			id:    i + 1
			hport: base + 2 * i
			xport: base + 2 * i + 1
			dir:   os.join_path(root, 'n${i + 1}')
		}
	}
	for d in ds {
		if reuse != '' {
			continue
		}
		os.mkdir_all(d.dir) or { panic(err) }
		mut voters := ''
		for o in ds {
			voters += ' [voter id=${o.id} url="xsp://127.0.0.1:${o.xport}" did="${dids[o.id - 1]}"]'
		}
		os.write_file(os.join_path(d.dir, 'serve.cx'), '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [stores [store name="m" url="file://${d.dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${dids[d.id - 1]}" seed-env="CX_GRP_SEED_${d.id}"]
    [group name="g" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${voters}]]]') or {
			panic(err)
		}
	}
	bin := mp_cx()
	for mut d in ds {
		init := if d.id == 1 && reuse == '' { ' --init' } else { '' }
		r :=
			os.execute('${bin} store-serve --config ${d.dir}/serve.cx --allow-all${init} >>${d.dir}/serve.log 2>&1 & echo \$!')
		d.pid = r.output.trim_space().int()
		assert d.pid > 0
	}
	defer {
		for d in ds {
			os.execute('kill ${d.pid}')
		}
	}
	for d in ds {
		mut up := false
		for _ in 0 .. 200 {
			h :=
				os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:${d.hport}/cx-store/v1/health')
			if h.output.trim_space() == '200' {
				up = true
				break
			}
			time.sleep(100 * time.millisecond)
		}
		assert up, 'daemon ${d.id} did not come up'
	}
	mut leader := 0
	for _ in 0 .. 300 {
		leader = mp_leader(ds)
		if leader > 0 {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert leader > 0
	// M87_AT=follower: the writer opens its journal at a follower (the kind writer opened at cxs-0)
	at := if os.getenv('M87_AT') == 'follower' && nv > 1 {
		if leader == 1 { 2 } else { 1 }
	} else {
		leader
	}
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	wout := os.join_path(root, 'writer.out')
	os.write_file(wout, '') or { panic(err) }
	prog := "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n" +
		'[?let [= \$j [\$journal:open "cx-store+xsp://127.0.0.1:${ds[at -
		1].xport}/m" "t" {group: "g" group-voters: "${urls.join(' ')}" xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
		'  [?for [in \$i [\$range 1 ${total}]] [yield\n' +
		'    [?let [= \$r [\$journal:append \$j [like i=[\$concat "w" [\$string \$i]]] {actor: "u" authority: "a"}]]\n' +
		'      [?match \$r [case [err \$e] [\$io:append-file "${wout}" [\$concat "e " [\$string \$i] "\\n"]]]\n' +
		'        [else [\$io:append-file "${wout}" [\$concat [\$string \$r@seq] "\\n"]]]]]]]]\n'
	os.write_file(os.join_path(root, 'writer.cx'), prog) or { panic(err) }
	wr := os.execute('${bin} --allow-all ${root}/writer.cx >${root}/writer.log 2>&1 & echo \$!')
	wpid := wr.output.trim_space().int()
	assert wpid > 0
	defer {
		os.execute('kill ${wpid}')
	}
	t0 := time.now()
	mut lines := ['# voters=${nv} leader=${leader} at=${at} root=${root} cx=${bin}',
		'# entries secs rate role:id:rss_kib ...']
	mut s0 := '0 0 0'
	for d in ds {
		s0 += ' ${if d.id == leader { 'L' } else { 'F' }}:${d.id}:${mp_rss(d.pid)}'
	}
	lines << s0
	os.write_file(out, lines.join('\n') + '\n') or { panic(err) }
	mut next := step
	mut last_n := 0
	mut last_t := t0
	mut stalled := 0
	for next <= total {
		time.sleep(500 * time.millisecond)
		n := mp_count(wout)
		if n == last_n {
			stalled++
			if stalled > 240 {
				lines << '# stalled at ${n}'
				break
			}
		} else {
			stalled = 0
		}
		last_n = n
		if n >= next {
			now := time.now()
			secs := (now - t0).seconds()
			rate := f64(step) / (now - last_t).seconds()
			last_t = now
			mut s := '${n} ${secs:.1f} ${rate:.0f}'
			for d in ds {
				s += ' ${if d.id == leader { 'L' } else { 'F' }}:${d.id}:${mp_rss(d.pid)}:${mp_marked(d)}'
			}
			lines << s
			os.write_file(out, lines.join('\n') + '\n') or { panic(err) }
			next += step
		}
	}
	for d in ds {
		os.execute('vmmap -summary ${d.pid} > ${out}.vmmap.${d.id} 2>&1')
	}
	errs := os.execute('grep -c "^e " ${wout}').output.trim_space()
	lines << '# writer errors ${errs}'
	os.write_file(out, lines.join('\n') + '\n') or { panic(err) }
}

// the live heap (MB) the daemon's collections marked: the smallest over the
// [gc] lines past the first `from` of its log (transient garbage of a round
// is collected by some cycle of it; what every cycle marks is held)
fn mp_gc_lines(d MpDaemon) []string {
	log := os.read_file('${d.dir}/serve.log') or { return []string{} }
	return log.split_into_lines().filter(it.starts_with('[gc '))
}

fn mp_min_marked(d MpDaemon, from int) int {
	ls := mp_gc_lines(d)
	mut best := -1
	for i in from .. ls.len {
		m := ls[i].all_after('marked=').all_before('MB').int()
		if best < 0 || m < best {
			best = m
		}
	}
	return best
}

// cx-platform-store#87, the whole-process bound: a daemon that has served
// reads of 200,000 entries (a 2,000-entry stream paged 500 at a time, 100
// times) holds a live heap within 16 MB of the one it held after 20,000; each
// is measured over the next 20,000 entries it serves. The
// registry kept every read's journal handle with the entry texts it cached:
// in kind the voters reached 4.8 to 7.3 GB, here the heap grew ~40 MB per
// 120,000 entries read. Off unless CX_STORE_MEM_PROC is set (it starts a
// daemon, a writer and readers; ~2 minutes).
fn test_a_daemon_serving_reads_holds_a_bounded_heap() {
	if os.getenv('CX_STORE_MEM_PROC') == '' {
		return
	}
	root := os.join_path(os.temp_dir(), 'cx_m87r_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	did := code.did_key_from_seed(hex.decode(mp_seeds[0]) or { panic(err) }) or { panic(err) }
	os.setenv('CX_GRP_SEED_1', mp_seeds[0], true)
	os.setenv('CX_GRP_CLIENT_SEED', mp_client_seed, true)
	cdid := code.did_key_from_seed(hex.decode(mp_client_seed) or { panic(err) }) or { panic(err) }
	base := 43000 + (os.getpid() % 500) * 4
	mut d := MpDaemon{
		id:    1
		hport: base
		xport: base + 1
		dir:   os.join_path(root, 'n1')
	}
	os.mkdir_all(d.dir) or { panic(err) }
	os.write_file(os.join_path(d.dir, 'serve.cx'), '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [stores [store name="m" url="file://${d.dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${did}" seed-env="CX_GRP_SEED_1"]
    [group name="g" node=1 mount="m" tenant="t" dir="${d.dir}/group" [voter id=1 url="xsp://127.0.0.1:${d.xport}" did="${did}"]]]]') or {
		panic(err)
	}
	bin := mp_cx()
	r :=
		os.execute('VGC_GCTRACE=1 ${bin} store-serve --config ${d.dir}/serve.cx --allow-all --init >>${d.dir}/serve.log 2>&1 & echo \$!')
	d.pid = r.output.trim_space().int()
	assert d.pid > 0
	defer {
		os.execute('kill ${d.pid}')
	}
	mut up := false
	for _ in 0 .. 300 {
		h :=
			os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:${d.hport}/cx-store/v1/health')
		if h.output.trim_space() == '200' && mp_leader([d]) == 1 {
			up = true
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert up, 'the daemon did not come up and lead'
	open := '[\$journal:open "cx-store+xsp://127.0.0.1:${d.xport}/m" "t" {group: "g" group-voters: "xsp://127.0.0.1:${d.xport}" xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n"
	wprog := libs + '[?let [= \$j ${open}]\n' +
		'      [= \$n [?for [in \$i [\$range 1 2000]] [yield [?match [\$journal:append \$j [like i=[\$concat "w" [\$string \$i]]] {actor: "u" authority: "a"}]\n' +
		'                [case [err \$e] 0] [else 1]]]]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "appended " [\$string [\$sum \$n]]]]]\n'
	os.write_file(os.join_path(root, 'w.cx'), wprog) or { panic(err) }
	w := os.execute('${bin} --allow-all ${root}/w.cx')
	assert w.exit_code == 0 && w.output.contains('appended 2000'), 'the writer: ${w.output}'
	// `rounds` reads of seq 1..2000, 500 a page; prints the entries it read
	read := fn [bin, root, libs, open] (rounds int) int {
		prog := libs + '[?let [= \$j ${open}]\n' +
			'      [= \$n [?for [in \$r [\$range 1 ${rounds}]] [in \$p [\$range 0 3]]\n' +
			'               [yield [?let [= \$es [\$journal:slice \$j [+ [* \$p 500] 1] [* [+ \$p 1] 500]]]\n' +
			'                        [?match \$es [case [err \$y] 0] [else [\$sum [?for [in \$e \$es] [where [= [\$name \$e] "entry"]] [yield 1]]]]]]]]]\n' +
			'  [\$io:write-line [\$env:stdout] [\$concat "read " [\$string [\$sum \$n]]]]]\n'
		os.write_file(os.join_path(root, 'r.cx'), prog) or { panic(err) }
		o := os.execute('${bin} --allow-all ${root}/r.cx')
		assert o.exit_code == 0, 'the reader: ${o.output}'
		return o.output.all_after('read ').trim_space().int()
	}
	// each figure is the smallest live heap over the collections of a measuring
	// round of 20,000 entries read (a 2,000-entry round may run no collection)
	assert read(10) == 20000
	g1 := mp_gc_lines(d).len
	assert read(10) == 20000
	g1e := mp_gc_lines(d).len
	at20k := mp_min_marked(d, g1)
	assert read(80) == 160000
	g2 := mp_gc_lines(d).len
	assert read(10) == 20000
	g2e := mp_gc_lines(d).len
	at200k := mp_min_marked(d, g2)
	rss := mp_rss(d.pid)
	println('m87 read bound: live heap ${at20k} MB after 20,000 entries read (${g1e - g1} collections), ${at200k} MB after 200,000 (${g2e - g2} collections); RSS ${rss} KiB')
	assert at20k >= 0 && at200k >= 0, 'the daemon logged no collection in a round (VGC_GCTRACE=1)'
	assert at200k - at20k <= 16, 'the live heap grew ${at200k - at20k} MB between 20,000 and 200,000 entries read (${at20k} -> ${at200k} MB)'
}

// cx-platform-store#88, the ten-pass bound: a daemon serving reads holds a flat
// live heap — ten passes of 120,000 entries read (a 2,000-entry stream paged 500
// at a time, 60 times a pass), the live heap of the last pass within 4 MB of the
// second's (the first warms the store's caches). Each figure is the smallest live
// heap over the pass's collections. The issue read ~14 bytes kept per entry read
// (7 -> 17 MB over six passes); before cx-platform-store#87 a daemon kept ~350
// (store 601168b: 6 -> 387 MB over these ten passes). Off unless
// CX_STORE_MEM_PROC is set (~2 minutes); M87_CX names the cx it runs.
fn test_a_daemon_serving_reads_holds_a_flat_heap_over_ten_passes() {
	if os.getenv('CX_STORE_MEM_PROC') == '' {
		return
	}
	root := os.join_path(os.temp_dir(), 'cx_m88_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	did := code.did_key_from_seed(hex.decode(mp_seeds[0]) or { panic(err) }) or { panic(err) }
	os.setenv('CX_GRP_SEED_1', mp_seeds[0], true)
	os.setenv('CX_GRP_CLIENT_SEED', mp_client_seed, true)
	cdid := code.did_key_from_seed(hex.decode(mp_client_seed) or { panic(err) }) or { panic(err) }
	base := 45000 + (os.getpid() % 500) * 4
	mut d := MpDaemon{
		id:    1
		hport: base
		xport: base + 1
		dir:   os.join_path(root, 'n1')
	}
	os.mkdir_all(d.dir) or { panic(err) }
	os.write_file(os.join_path(d.dir, 'serve.cx'), '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [stores [store name="m" url="file://${d.dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${did}" seed-env="CX_GRP_SEED_1"]
    [group name="g" node=1 mount="m" tenant="t" dir="${d.dir}/group" [voter id=1 url="xsp://127.0.0.1:${d.xport}" did="${did}"]]]]') or {
		panic(err)
	}
	bin := mp_cx()
	r :=
		os.execute('VGC_GCTRACE=1 ${bin} store-serve --config ${d.dir}/serve.cx --allow-all --init >>${d.dir}/serve.log 2>&1 & echo \$!')
	d.pid = r.output.trim_space().int()
	assert d.pid > 0
	defer {
		os.execute('kill ${d.pid}')
	}
	mut up := false
	for _ in 0 .. 300 {
		h :=
			os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:${d.hport}/cx-store/v1/health')
		if h.output.trim_space() == '200' && mp_leader([d]) == 1 {
			up = true
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert up, 'the daemon did not come up and lead'
	open := '[\$journal:open "cx-store+xsp://127.0.0.1:${d.xport}/m" "t" {group: "g" group-voters: "xsp://127.0.0.1:${d.xport}" xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n"
	wprog := libs + '[?let [= \$j ${open}]\n' +
		'      [= \$n [?for [in \$i [\$range 1 2000]] [yield [?match [\$journal:append \$j [like i=[\$concat "w" [\$string \$i]]] {actor: "u" authority: "a"}]\n' +
		'                [case [err \$e] 0] [else 1]]]]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "appended " [\$string [\$sum \$n]]]]]\n'
	os.write_file(os.join_path(root, 'w.cx'), wprog) or { panic(err) }
	w := os.execute('${bin} --allow-all ${root}/w.cx')
	assert w.exit_code == 0 && w.output.contains('appended 2000'), 'the writer: ${w.output}'
	// one pass: 60 reads of seq 1..2000, 500 a page — 120,000 entries
	prog := libs + '[?let [= \$j ${open}]\n' +
		'      [= \$n [?for [in \$r [\$range 1 60]] [in \$p [\$range 0 3]]\n' +
		'               [yield [?let [= \$es [\$journal:slice \$j [+ [* \$p 500] 1] [* [+ \$p 1] 500]]]\n' +
		'                        [?match \$es [case [err \$y] 0] [else [\$sum [?for [in \$e \$es] [where [= [\$name \$e] "entry"]] [yield 1]]]]]]]]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "read " [\$string [\$sum \$n]]]]]\n'
	os.write_file(os.join_path(root, 'r.cx'), prog) or { panic(err) }
	mut heaps := []int{}
	for _ in 0 .. 10 {
		g0 := mp_gc_lines(d).len
		o := os.execute('${bin} --allow-all ${root}/r.cx')
		assert o.exit_code == 0 && o.output.contains('read 120000'), 'the reader: ${o.output}'
		heaps << mp_min_marked(d, g0)
	}
	println('m88 ten passes of 120,000 entries read: live heap ${heaps} MB; RSS ${mp_rss(d.pid)} KiB')
	assert heaps.all(it >= 0), 'a pass ran no collection (VGC_GCTRACE=1): ${heaps}'
	assert heaps[9] - heaps[1] <= 4, 'the live heap grew ${heaps[9] - heaps[1]} MB over passes 2 to 10 of 120,000 entries read: ${heaps} MB'
}
