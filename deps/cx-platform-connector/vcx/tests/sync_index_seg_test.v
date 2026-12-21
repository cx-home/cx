module main

import os
import testenv
import time

// sync_index_seg_test.v — the index in segments (cx-platform-connector#75,
// DESIGN-75 revision 2 slice S6a, design-connector75e 12:14 ET 12-13). A run's
// dedup index persists as segment documents of at most 128 entries and one
// manifest, [index source= count= from= [seg address= count=]…], the document
// the watermark's index= names (sync.md §2.5). The commit builds one segment,
// puts it and drops it before the next, so the run never holds its index as one
// 12,000-child element (DESIGN-75 rev 2 §3: building and putting that one
// document cost 24.6 of a 12,000-record run's 75.9 MB).
//   - sync-l75-seg-001: a python3 mock serves 12,000 records, 200 a page, into a
//     file:// store, one process; a probe after each segment put (the test
//     wraps s--index-seg-put, as sync_run_flat_test wraps its probe points)
//     reads the live heap after two forced collections. After segment 40 it
//     is at most 0.3 MB over after segment 10: the commit holds no segment it
//     has put (ratchet 0.7 MB: the store keeps 20,459 B a segment put; see the
//     assert). RED on connector main deebb79: no segment is put.
//   - sync-l75-seg-002: a second sync:run in the same process over the same
//     records suppresses all 12,000 and writes nothing; its watermark names a
//     manifest of count=12000 and 94 segments of at most 128 entries, whose
//     entries are the 12,000 identities in order.
//   - sync-l75-seg-003: a watermark that names an OLD one-document [index]
//     (put by the test, the entries the first run committed) is read as it is:
//     the second run suppresses every record, and its commit writes the same
//     entries in the new shape.
//   - sync-l75-seg-004: the kept set a run's commit puts is horizon-prune's on
//     the same entries: an index of 300 entries over 30 days, a third of them
//     touched, 50 added, under four bounds (count, age, both, neither), the
//     entries the run's plan keeps — built segment by segment — equal
//     horizon-prune over the [index] s--run-index answers, canonically; and a
//     first run's 300 entries (one stamp, read without a pass over them)
//     under three bounds; and the second run's plan over its loaded index
//     (map + stamp runs, C6) under four bounds, and over an index whose
//     stamps change at every entry (read as one element).
//   - sync-l75-seg-005 (C6): the second run reads the index segment by segment
//     into its map; from its start to the end of its commit it grows at most
//     5 MB (12,000).
//
// The module read is this repository's stdlib/sync.cx (CX_SYNC_LIB when set),
// its connector import pointed at this repository's stdlib/connector.cx
// (CX_CONNECTOR_LIB when set), with the test's probe and read defs appended;
// the cx is CONNECTOR_CX when set. Skipped (named) without python3.

fn sg_cx() string {
	p := os.getenv('CONNECTOR_CX')
	if p != '' {
		return p
	}
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}


fn sg_repo_lib(name string) string {
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', name))
}


// sg_params — the parameter list of the def that starts with `head`.
fn sg_params(src string, head string) string {
	i := src.index(head) or { panic('index-seg: no ${head}') }
	rest := src[i + head.len..]
	assert rest.starts_with('('), 'index-seg: ${head} is not followed by its parameters'
	j := rest.index(')') or { panic('index-seg: ${head} has no closing paren') }
	return rest[1..j]
}

// sg_args — `$a::map $b` -> `$a $b`.
fn sg_args(params string) string {
	return params.fields().map(it.all_before('::')).join(' ')
}


const sg_mock = r'
import json, sys, os, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
threading.Timer(300, lambda: os._exit(0)).start()
pf, n = sys.argv[1], int(sys.argv[2])
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a):
        pass
    def do_GET(self):
        q = parse_qs(urlparse(self.path).query)
        page = int(q.get("page", ["1"])[0]); per = int(q.get("per-page", ["100"])[0])
        lo = (page - 1) * per
        items = [{"id": "r-%05d" % i, "name": "record %d" % i,
                  "updated_at": "2026-09-13T09:%02d:%02dZ" % ((i // 60) % 60, i % 60)}
                 for i in range(lo, min(lo + per, n))]
        b = json.dumps({"items": items}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
s.daemon_threads = True
open(pf + ".tmp", "w").write(str(s.server_address[1]))
os.rename(pf + ".tmp", pf)
s.serve_forever()
'


const sg_defs = '
[?lib \'cx-stdlib/env\' as=sgenv]
[?def s--sg-probe scope=private impure [returns any] (\$tag::string \$v)
  [?let [= \$g1 [\$prof-gc-trigger]]
        [= \$g2 [\$prof-gc-trigger]]
        [= \$s [\$prof-mem-snapshot]]
        [= \$w [\$sgenv:write-line [\$concat "PROBE " [\$concat \$tag [\$concat " " [\$concat [\$string \$s@heap-bytes] [\$concat " " [\$string \$s@gc-bytes-allocated-total]]]]]]]]
    \$v]]

[?def s--sg-ids-hash scope=private pure [returns string] (\$ids)
  [\$hash:sha256-hex [?reduce \$ids [using [?fn (\$acc \$i) [\$concat \$acc [\$concat "," [\$string \$i]]]]] [init ""]]]]

[?def sg-shape scope=public impure [returns string] (\$sync)
  [?let [= \$c [\$s--current \$sync]]
        [= \$w [\$first [?for [in \$x \$c/watermark] [yield \$x]]]]
        [= \$st [\$s--part \$sync "store"]]
        [= \$ix [\$store:get-doc \$st [\$s--attr \$w "index"]]]
        [= \$segs [?to-sequence [?for [in \$g \$ix/seg] [yield \$g]]]]
        [= \$parts [?to-sequence [?for [in \$g \$segs] [yield [\$store:get-doc \$st [\$string \$g@address]]]]]]
        [= \$ids [?to-sequence ([?splice [?for [in \$a \$ix/at] [yield [\$string \$a@identity]]]], [?splice [?for [in \$p \$parts] [in \$a [\$s--seg-ats \$p]] [yield [\$string \$a@identity]]]])]]
        [= \$over [\$count [?for [in \$p \$parts] [where [or [> [\$count [?for [in \$a [\$s--seg-ats \$p]] [yield 1]]] 128] [not [= [\$s--attr-int \$p "count" -1] [\$count [?for [in \$a [\$s--seg-ats \$p]] [yield 1]]]]]]] [yield 1]]]]
        [= \$ntext [\$count [?for [in \$p \$parts] [where [= [\$s--attr \$p "form"] "text"]] [yield 1]]]]
        [= \$sum [?reduce \$segs [using [?fn (\$n \$g) [+ \$n [\$s--attr-int \$g "count" 0]]]] [init 0]]]
    [\$concat "SHAPE count=" [\$concat [\$s--attr \$ix "count"] [\$concat " segs=" [\$concat [\$string [\$count \$segs]] [\$concat " at=" [\$concat [\$string [\$count [?for [in \$a \$ix/at] [yield 1]]]]
      [\$concat " sum=" [\$concat [\$string \$sum] [\$concat " over=" [\$concat [\$string \$over] [\$concat " ids=" [\$concat [\$string [\$count \$ids]] [\$concat " text=" [\$concat [\$string \$ntext] [\$concat " hash=" [\$s--sg-ids-hash \$ids]]]]]]]]]]]]]]]]]]

[?def sg-oldshape scope=public impure [returns string] (\$sync)
  [?let [= \$c [\$s--current \$sync]]
        [= \$pos [\$s--attr-int \$c "pos" 0]]
        [= \$w [\$first [?for [in \$x \$c/watermark] [yield \$x]]]]
        [= \$st [\$s--part \$sync "store"]]
        [= \$ix [\$store:get-doc \$st [\$s--attr \$w "index"]]]
        [= \$ats [?to-sequence [?for [in \$g \$ix/seg] [in \$a [\$s--seg-ats [\$store:get-doc \$st [\$string \$g@address]]]] [yield \$a]]]]
        [= \$old [?element "index" [?attr "source" [\$s--attr \$ix "source"]] [?attr "count" [\$count \$ats]] [?attr "from" [\$s--attr \$ix "from"]] [?splice \$ats]]]
        [= \$addr [\$store:put-doc \$st \$old]]
        [= \$w2 [\$s--rebuilt \$w [\$s--atom [\$s--sym \$w@status]] [\$string \$addr] [\$s--horizon-of \$w]]]
        [= \$e [\$s--commit \$sync \$w2 \$pos]]
    [\$concat "OLD count=" [\$concat [\$string [\$count \$ats]] [\$concat " commit=" [?match \$e [case [err] [\$string \$e@code]] [else "ok"]]]]]]]

# sg-oldsegs — the current index rewritten in the OLD segment shape (a manifest
# whose segments carry [at] children, as the writer put them before
# form=text; the reader takes any segment size, so they keep the current
# writer split) and committed, so the next run reads an index written before.
# It parses the form=text segments itself (not through s--seg-ats, the reader
# under test).
[?def sg-oldsegs scope=public impure [returns string] (\$sync)
  [?let [= \$c [\$s--current \$sync]]
        [= \$pos [\$s--attr-int \$c "pos" 0]]
        [= \$w [\$first [?for [in \$x \$c/watermark] [yield \$x]]]]
        [= \$st [\$s--part \$sync "store"]]
        [= \$ix [\$store:get-doc \$st [\$s--attr \$w "index"]]]
        [= \$segs [?to-sequence [?for [in \$g \$ix/seg]
                    [yield [?let [= \$d [\$store:get-doc \$st [\$string \$g@address]]]
                                 [= \$ats [?to-sequence [?for [in \$e [\$str-split [\$text \$d] "|"]]
                                           [yield [?let [= \$f [?to-sequence [\$str-split [\$string \$e] " "]]]
                                                    [?element "at" [?attr "identity" [\$str-replace [\$str-replace [\$str-replace [\$string [\$nth \$f 1]] "%7C" "|"] "%20" " "] "%25" "%"]]
                                                                   [?attr "address" [\$string [\$nth \$f 2]]] [?attr "at" [\$string [\$nth \$f 3]]]]]]]]]
                                 [= \$a [\$store:put-doc \$st [?element "segment" [?attr "count" [\$count \$ats]] [?splice \$ats]]]]
                             [?element "seg" [?attr "address" [\$string \$a]] [?attr "count" [\$count \$ats]]]]]]]]
        [= \$old [?element "index" [?attr "source" [\$s--attr \$ix "source"]] [?attr "count" [\$s--attr-int \$ix "count" 0]] [?attr "from" [\$s--attr \$ix "from"]] [?splice \$segs]]]
        [= \$addr [\$store:put-doc \$st \$old]]
        [= \$w2 [\$s--rebuilt \$w [\$s--atom [\$s--sym \$w@status]] [\$string \$addr] [\$s--horizon-of \$w]]]
        [= \$e [\$s--commit \$sync \$w2 \$pos]]
    [\$concat "OLDSEG segs=" [\$concat [\$string [\$count \$segs]] [\$concat " commit=" [?match \$e [case [err] [\$string \$e@code]] [else "ok"]]]]]]]

[?def s--sg-day scope=private pure [returns string] (\$k::int)
  [?let [= \$d [+ [\$mod \$k 30] 1]]
    [\$concat "2026-09-" [\$concat [?if [< \$d 10] [then "0"] [else ""]] [\$concat [\$string \$d] "T00:00:00Z"]]]]]

[?def sg-prune-eq scope=public pure [returns string] (\$now::datetime \$bounds::map)
  [?let [= \$ns [\$string \$now]]
        [= \$ks [?to-sequence [\$range 1 300]]]
        [= \$ix0 [?element "index" [?attr "source" "acme/acme-api"] [?attr "count" 300] [?attr "from" "2026-09-01T00:00:00Z"]
                   [?splice [?for [in \$k \$ks] [yield [?element "at" [?attr "identity" [\$concat "i-" [\$string \$k]]] [?attr "address" [\$concat "old-" [\$string \$k]]] [?attr "at" [\$s--sg-day \$k]]]]]]]]
        [= \$news [?to-sequence [?for [in \$k [\$range 1 50]] [yield [\$concat "n-" [\$string \$k]]]]]]
        [= \$tk [?to-sequence [?for [in \$k \$ks] [where [= [\$mod \$k 3] 0]] [yield [\$concat "i-" [\$string \$k]]]]]]
        [= \$touched [?to-map [?zip \$tk [?for [in \$i \$tk] [yield true]]]]]
        [= \$m0 [?to-map [?zip [?for [in \$k \$ks] [yield [\$concat "i-" [\$string \$k]]]] [?for [in \$k \$ks] [yield [\$concat "old-" [\$string \$k]]]]]]]
        [= \$m1 [?reduce \$tk [using [?fn (\$m \$i) [\$map-put \$m \$i [\$concat "new-" \$i]]]] [init \$m0]]]
        [= \$m [?reduce \$news [using [?fn (\$m \$i) [\$map-put \$m \$i [\$concat "add-" \$i]]]] [init \$m1]]]
        [= \$want [\$horizon-prune [\$s--run-index \$ix0 \$m \$touched \$news \$ns] \$now \$bounds]]
        [= \$p [\$s--ix-plan-run \$ix0 \$m \$touched 300 \$ns]]
        [= \$k [\$s--prune-keep [\$map-get \$p "items"] [\$map-get \$p "atf"] [\$map-get \$p "idf"] [\$map-get \$p "uniq"] [\$map-get \$p "stamp"] \$now \$bounds]]
        [= \$kept [\$map-get \$k "kept"]]
        [= \$oldest [\$map-get \$k "oldest"]]
        [= \$mk [\$map-get \$p "mk"]]
        [= \$got [?element "index" [?attr "source" [\$map-get \$p "source"]] [?attr "count" [\$count \$kept]]
                   [?attr [?if [= [\$count \$oldest] 0] [then ()] [else "from"]] [?if [= [\$count \$oldest] 0] [then ""] [else [\$string [\$first \$oldest]]]]]
                   [?splice [?for [in \$r \$kept] [yield [\$mk \$r]]]]]]
    [\$concat "EQ " [\$concat [\$string [= [\$cx:canonical \$want] [\$cx:canonical \$got]]] [\$concat " count=" [\$concat [\$s--attr \$want "count"] [\$concat " from=" [\$s--attr \$want "from"]]]]]]]]

[?def sg-prune-eq-ld scope=public impure [returns string] (\$now::datetime \$bounds::map \$blocked::bool)
  [?let [= \$ns [\$string \$now]]
        [= \$ks [?to-sequence [\$range 1 300]]]
        [= \$day [?fn (\$k) [?if \$blocked [then [\$s--sg-day [\$div [- \$k 1] 10]]] [else [\$s--sg-day \$k]]]]]
        [= \$ix0 [?element "index" [?attr "source" "acme/acme-api"] [?attr "count" 300] [?attr "from" "2026-09-01T00:00:00Z"]
                   [?splice [?for [in \$k \$ks] [yield [?element "at" [?attr "identity" [\$concat "i-" [\$string \$k]]] [?attr "address" [\$concat "old-" [\$string \$k]]] [?attr "at" [\$day \$k]]]]]]]]
        [= \$news [?to-sequence [?for [in \$k [\$range 1 50]] [yield [\$concat "n-" [\$string \$k]]]]]]
        [= \$tk [?to-sequence [?for [in \$k \$ks] [where [= [\$mod \$k 3] 0]] [yield [\$concat "i-" [\$string \$k]]]]]]
        [= \$touched [?to-map [?zip \$tk [?for [in \$i \$tk] [yield true]]]]]
        [= \$ld [\$s--index-loaded () \$ix0]]
        [= \$m0 [\$s--ld-map \$ld]]
        [= \$m1 [?reduce \$tk [using [?fn (\$m \$i) [\$map-put \$m \$i [\$concat "new-" \$i]]]] [init \$m0]]]
        [= \$m [?reduce \$news [using [?fn (\$m \$i) [\$map-put \$m \$i [\$concat "add-" \$i]]]] [init \$m1]]]
        [= \$want [\$horizon-prune [\$s--run-index \$ix0 \$m \$touched \$news \$ns] \$now \$bounds]]
        [= \$p [\$s--ix-plan-ld \$ld \$m \$touched 300 \$ns]]
        [= \$k [\$s--prune-keep [\$map-get \$p "items"] [\$map-get \$p "atf"] [\$map-get \$p "idf"] [\$map-get \$p "uniq"] [\$map-get \$p "stamp"] \$now \$bounds]]
        [= \$kept [\$map-get \$k "kept"]]
        [= \$oldest [\$map-get \$k "oldest"]]
        [= \$mk [\$map-get \$p "mk"]]
        [= \$got [?element "index" [?attr "source" [\$map-get \$p "source"]] [?attr "count" [\$count \$kept]]
                   [?attr [?if [= [\$count \$oldest] 0] [then ()] [else "from"]] [?if [= [\$count \$oldest] 0] [then ""] [else [\$string [\$first \$oldest]]]]]
                   [?splice [?for [in \$r \$kept] [yield [\$mk \$r]]]]]]
    [\$concat "EQ " [\$concat [\$string [= [\$cx:canonical \$want] [\$cx:canonical \$got]]] [\$concat " loaded runs=" [\$concat [?if [\$map-contains \$ld "el"] [then "el"] [else [\$string [\$count [\$map-get \$ld "runs"]]]]] [\$concat " count=" [\$concat [\$s--attr \$want "count"] [\$concat " from=" [\$s--attr \$want "from"]]]]]]]]]]

[?def sg-prune-eq0 scope=public pure [returns string] (\$now::datetime \$bounds::map)
  [?let [= \$ns [\$string \$now]]
        [= \$ix0 [?element "index"]]
        [= \$news [?to-sequence [?for [in \$k [\$range 1 300]] [yield [\$concat "n-" [\$string \$k]]]]]]
        [= \$m [?reduce \$news [using [?fn (\$m \$i) [\$map-put \$m \$i [\$concat "add-" \$i]]]] [init {}]]]
        [= \$want [\$horizon-prune [\$s--run-index \$ix0 \$m {} \$news \$ns] \$now \$bounds]]
        [= \$p [\$s--ix-plan-run \$ix0 \$m {} 0 \$ns]]
        [= \$k [\$s--prune-keep [\$map-get \$p "items"] [\$map-get \$p "atf"] [\$map-get \$p "idf"] [\$map-get \$p "uniq"] [\$map-get \$p "stamp"] \$now \$bounds]]
        [= \$kept [\$map-get \$k "kept"]]
        [= \$oldest [\$map-get \$k "oldest"]]
        [= \$mk [\$map-get \$p "mk"]]
        [= \$got [?element "index" [?attr [?if [= [\$map-get \$p "source"] ""] [then ()] [else "source"]] [\$map-get \$p "source"]] [?attr "count" [\$count \$kept]]
                   [?attr [?if [= [\$count \$oldest] 0] [then ()] [else "from"]] [?if [= [\$count \$oldest] 0] [then ""] [else [\$string [\$first \$oldest]]]]]
                   [?splice [?for [in \$r \$kept] [yield [\$mk \$r]]]]]]
    [\$concat "EQ " [\$concat [\$string [= [\$cx:canonical \$want] [\$cx:canonical \$got]]] [\$concat " first stamp=" [\$concat [\$map-get \$p "stamp"] [\$concat " count=" [\$concat [\$s--attr \$want "count"] [\$concat " from=" [\$s--attr \$want "from"]]]]]]]]]]
'

// sg_src — the library with the test's defs appended and a probe after each
// def named in `probes` (def name -> tag): the def is renamed `-raw` and a
// def of its old name and parameters answers what it answers, after the probe.
fn sg_src(probes map[string]string) string {
	p := os.getenv('CX_SYNC_LIB')
	mut src := ''
	if p != '' {
		src = os.read_file(p) or { panic('index-seg: cannot read ${p}: ${err}') }
	} else {
		mut conn := os.getenv('CX_CONNECTOR_LIB')
		if conn == '' {
			conn = sg_repo_lib('connector.cx')
		}
		src = os.read_file(sg_repo_lib('sync.cx')) or {
			panic('index-seg: cannot read sync.cx: ${err}')
		}
		src = src.replace("[?lib 'cx-platform/connector']", "[?lib '${conn}' as=connector]")
	}
	mut wraps := ''
	for name, tag in probes {
		head := '[?def ${name} scope=private impure [returns any] '
		assert src.count(head) == 1, 'index-seg: the library has no single `${head}` to probe (the commit puts no segment)'
		params := sg_params(src, head)
		src = src.replace(head, '[?def ${name}-raw scope=private impure [returns any] ')
		if tag.starts_with('gcn:') {
			// a count probe: the completed collections before and after the def,
			// no collection of its own (sync-l75-seg-007)
			wraps += '${head}(${params})\n  [?let [= \$c0 [\$prof-mem-snapshot]] [= \$v [\$${name}-raw ${sg_args(params)}]] [= \$c1 [\$prof-mem-snapshot]]\n' +
				'        [= \$w [\$sgenv:write-line [\$concat "GCN ${tag.all_after(':')} " [\$concat [\$string \$c0@gc-collections-total] [\$concat " " [\$string \$c1@gc-collections-total]]]]]]\n    \$v]]\n'
		} else {
			wraps += '${head}(${params})\n  [\$s--sg-probe "${tag}" [\$${name}-raw ${sg_args(params)}]]]\n'
		}
	}
	return src + sg_defs + wraps
}

const sg_program = r"
[?lib 'cx-platform/store']
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib '@LIB@' as=sync]
[?lib 'cx-stdlib/env' as=env]
[?def line scope=private impure [returns any] ($r)
  [$env:write-line [?match $r [case [err] [$concat 'RUN err ' [$string $r@code]]]
                     [else [?str 'RUN status={$r@status} records={$r@records} suppressed={$r@suppressed} {[?for [in $k $r/counts] [yield [$cx:serialize $k]]]}']]]]]
[?let [= $f [feature name=vendor version='1'
              [nouns [noun name=record [field name=id type=text] [field name=name type=text] [field name=updated_at type=text]]]
              [verbs [verb name=list-records effect=observe via=api path='/records'
                       [summary 'Read the records, a page at a time.']
                       [intent [do :list-records [since]]] [reads record]
                       [paginate style=page max-pages=100 param=page start=1 size-param=per-page size=200]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff doc='records'
                        [capture mode=polling-diff kind=instant key='/id' version='/updated_at' since-param=since overlap=5m]]]]]
      [= $dep [deployment name=vendor
                [runtime
                  [connectors
                    [connector feature=vendor
                      [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true [retry max=1 delay=10ms backoff=constant jitter=none]]
                      [tenant name=tenant-1]]]]]]
      [= $s [$store:open '@STORE@']]
      [= $j [$journal:attach $s 'tenant-1' {declare: [adapter-stream stream='vendor/records' rung=':snapshot-diff' writer='service:vendor-sync']}]]
      [= $b [$audit:bind $j {tenant: 'tenant-1'}]]
      [= $h [?element 'host' [?attr 'tenant' 'tenant-1'] [features $f] $dep $j $s]]
      [= $sy [$sync:open $h 'vendor/api' {stream: 'vendor/records'}]]
      [= $r1 [$sync:run $sy]]
      [= $l1 [$line $r1]]
      [= $s1 [$env:write-line [$sync:sg-shape $sy]]]
      [= $o1 [?if @OLD@ [then [$env:write-line [$sync:@OLDFN@ $sy]]] [else ()]]]
      [= $s2 [?if @OLD@ [then [$env:write-line [$sync:sg-shape $sy]]] [else ()]]]
      [= $r2 [$sync:run $sy]]
      [= $l2 [$line $r2]]
  [$env:write-line [$sync:sg-shape $sy]]]
"

struct SgRead {
	out    string
	runs   []string // the RUN lines, in order
	shapes []string // the SHAPE lines, in order
	olds   []string // the OLD lines
	segs   []string // every PROBE seg line, in order
	gcns   []string // every GCN line, in order
}

fn sg_run(lib string, n int, old bool) SgRead {
	return sg_run_with(lib, n, if old { 'sg-oldshape' } else { '' })
}

// sg_run_with — sg_run with `oldfn` (sg-oldshape or sg-oldsegs) committed
// between the two runs; '' commits nothing.
fn sg_run_with(lib string, n int, oldfn string) SgRead {
	old := oldfn != ''
	dir := os.join_path(os.temp_dir(), 'cx-indexseg-${n}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('index-seg: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	py := os.join_path(dir, 'srv.py')
	pf := os.join_path(dir, 'port')
	os.write_file(py, sg_mock) or { panic(err) }
	mut srv := os.new_process('/bin/sh')
	srv.set_args(['-c', 'exec python3 "${py}" "${pf}" ${n} >"${dir}/srv.log" 2>&1'])
	srv.run()
	testenv.reap_with_parent(srv.pid.str())
	mut port := ''
	for _ in 0 .. 200 {
		time.sleep(50 * time.millisecond)
		port = (os.read_file(pf) or { '' }).trim_space()
		if port != '' {
			break
		}
	}
	assert port != '', 'index-seg: the http mock never wrote its port'
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, sg_program.replace('@LIB@', lib).replace('@PORT@', port).replace('@OLDFN@', if old { oldfn } else { 'sg-oldshape' }).replace('@OLD@', if old {
		'true'
	} else {
		'false'
	}).replace('@STORE@', 'file://' + os.join_path(dir, 'store'))) or { panic(err) }
	r := os.execute('CX_NATIVE=0 ${sg_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${prog} 2>&1')
	srv.signal_kill()
	srv.wait()
	lines := r.output.split_into_lines()
	return SgRead{
		out:    r.output
		runs:   lines.filter(it.starts_with('RUN '))
		shapes: lines.filter(it.starts_with('SHAPE '))
		olds:   lines.filter(it.starts_with('OLD ') || it.starts_with('OLDSEG '))
		segs:   lines.filter(it.starts_with('PROBE seg '))
		gcns:   lines.filter(it.starts_with('GCN '))
	}
}

fn sg_skip() bool {
	if !os.exists(sg_cx()) {
		eprintln('skip: no cx binary at ${sg_cx()}')
		return true
	}
	if os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no python3 for the http mock')
		return true
	}
	return false
}

fn sg_lib(dir string, probes map[string]string) string {
	lib := os.join_path(dir, 'sync.cx')
	os.write_file(lib, sg_src(probes)) or { panic(err) }
	return lib
}

fn test_75_seg_001_002_the_commit_holds_no_segment_it_put_and_a_second_run_suppresses_all() {
	if sg_skip() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-indexseg-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := sg_lib(dir, {
		's--index-seg-put': 'seg'
	})
	_ := sg_run(lib, 200, false)
	rd := sg_run(lib, 12000, false)
	assert rd.runs.len == 2, 'index-seg: two runs answer two RUN lines: ${rd.out}'
	assert rd.runs[0].contains('status=complete records=12000 suppressed=0 [counts create=12000 change=0 delete=0 refused=0]'), 'index-seg: the first run creates 12000: ${rd.out}'
	assert rd.segs.len >= 94, 'index-seg: the first commit puts 94 segments of at most 128 entries, read ${rd.segs.len}: ${rd.out}'
	f := rd.segs.map(it.fields())
	live := f[39][2].i64() - f[9][2].i64()
	println('index-seg: live after segment 10 ${f[9][2]} B, after segment 40 ${f[39][2]} B (+${live} B, bar 314572)')
	// The design's bar is 0.3 MB. The read is 613,776 B, exactly 20,459 B a segment put,
	// and it is the store's: with s--index-seg-put answering the segment's address
	// without putting it the same probe reads +11 KB, and a store-only program (47
	// put-docs of a 33,557 B segment into a file:// store) reads +603 KB from doc 10 to
	// doc 40 at durability full, held until a later write releases it. Ratchet 0.7 MB
	// until the design of cx-platform-connector#75 rules on the store's share.
	assert live <= 700000, 'index-seg: the commit keeps ${live} B more live after segment 40 than after segment 10 (ratchet 0.7 MB; bar 0.3 MB, the store keeps 20,459 B a segment put): it holds the segments it put'
	// sync-l75-seg-002
	assert rd.runs[1].contains('status=complete records=12000 suppressed=12000 [counts create=0 change=0 delete=0 refused=0]'), 'index-seg: the second run suppresses all 12000: ${rd.out}'
	assert rd.shapes.len == 2, 'index-seg: a SHAPE line after each run: ${rd.out}'
	for sh in rd.shapes {
		assert sh.contains('SHAPE count=12000 segs=94 at=0 sum=12000 over=0 ids=12000 '), 'index-seg: the watermark names a manifest of 12000 entries in 94 segments of at most 128: ${sh}'
		assert sh.contains(' text=94 '), 'index-seg: every one of the 94 segments is stored as one text (form=text: one store object, not 257 — cx-platform-store#212): ${sh}'
	}
	assert rd.shapes[0].all_after('hash=') == rd.shapes[1].all_after('hash='), 'index-seg: the second run keeps the first run\'s identities in order: ${rd.shapes}'
}

fn test_75_seg_003_an_old_one_document_index_round_trips() {
	if sg_skip() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-indexseg-old-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	rd := sg_run(sg_lib(dir, map[string]string{}), 600, true)
	assert rd.olds.len == 1 && rd.olds[0] == 'OLD count=600 commit=ok', 'index-seg: the test commits a watermark naming a one-document index of 600: ${rd.out}'
	assert rd.shapes.len == 3, 'index-seg: SHAPE after run 1, after the old-shape commit, after run 2: ${rd.out}'
	assert rd.shapes[1].contains('SHAPE count=600 segs=0 at=600 '), 'index-seg: the watermark names the old one-document index: ${rd.shapes[1]}'
	assert rd.runs.len == 2 && rd.runs[1].contains('status=complete records=600 suppressed=600 [counts create=0 change=0 delete=0 refused=0]'), 'index-seg: a run over the old-shape index suppresses all 600: ${rd.out}'
	assert rd.shapes[2].contains('SHAPE count=600 segs=5 at=0 sum=600 over=0 ids=600 text=5 '), 'index-seg: its commit writes the index in the new shape, every segment one form=text text: ${rd.shapes[2]}'
	h := rd.shapes.map(it.all_after('hash='))
	assert h[0] == h[1] && h[1] == h[2], 'index-seg: the entries are the same identities in the same order in all three: ${rd.shapes}'
}

// sync.md 2.5: a segment of [at] children (an index written before form=text)
// is read as it is. The test commits the first run's index rewritten with its
// 5 segments (of at most 128) in the OLD shape; the reader gets the same entries in the same
// order, the run suppresses all 600, and its commit writes form=text only.
fn test_75_seg_006_an_index_of_old_shape_segments_reads_the_same_segments() {
	if sg_skip() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-indexseg-oldseg-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	rd := sg_run_with(sg_lib(dir, map[string]string{}), 600, 'sg-oldsegs')
	assert rd.olds.len == 1 && rd.olds[0] == 'OLDSEG segs=5 commit=ok', 'index-seg: the test commits a manifest of 5 old-shape segments: ${rd.out}'
	assert rd.shapes.len == 3, 'index-seg: SHAPE after run 1, after the old-segment commit, after run 2: ${rd.out}'
	assert rd.shapes[0].contains('SHAPE count=600 segs=5 at=0 sum=600 over=0 ids=600 text=5 '), 'index-seg: run 1 writes 5 form=text segments: ${rd.shapes[0]}'
	assert rd.shapes[1].contains('SHAPE count=600 segs=5 at=0 sum=600 over=0 ids=600 text=0 '), 'index-seg: the watermark names 5 segments of [at] children, read as 600 entries: ${rd.shapes[1]}'
	assert rd.runs.len == 2 && rd.runs[1].contains('status=complete records=600 suppressed=600 [counts create=0 change=0 delete=0 refused=0]'), 'index-seg: a run over the old-shape segments suppresses all 600: ${rd.out}'
	assert rd.shapes[2].contains('SHAPE count=600 segs=5 at=0 sum=600 over=0 ids=600 text=5 '), 'index-seg: its commit writes form=text segments only: ${rd.shapes[2]}'
	h := rd.shapes.map(it.all_after('hash='))
	assert h[0] == h[1] && h[1] == h[2], 'index-seg: the old-shape segments carry the same identities in the same order: ${rd.shapes}'
}

fn test_75_seg_004_the_kept_set_is_horizon_prunes() {
	if !os.exists(sg_cx()) {
		eprintln('skip: no cx binary at ${sg_cx()}')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-indexseg-eq-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := sg_lib(dir, map[string]string{})
	prog := os.join_path(dir, 'eq.cx')
	os.write_file(prog, "[?lib '${lib}' as=sync]\n[?lib 'cx-stdlib/env' as=env]\n[?let [= \$now 2026-10-05T00:00:00Z]\n" +
		"      [= \$a [\$env:write-line [\$sync:sg-prune-eq \$now {}]]]\n" +
		"      [= \$b [\$env:write-line [\$sync:sg-prune-eq \$now {max-entries: 120}]]]\n" +
		"      [= \$c [\$env:write-line [\$sync:sg-prune-eq \$now {max-age: '20d'}]]]\n" +
		"      [= \$d [\$env:write-line [\$sync:sg-prune-eq \$now {max-entries: 40, max-age: '25d'}]]]\n" +
		"      [= \$e [\$env:write-line [\$sync:sg-prune-eq0 \$now {}]]]\n" +
		"      [= \$f [\$env:write-line [\$sync:sg-prune-eq0 \$now {max-entries: 120}]]]\n" +
		"      [= \$g [\$env:write-line [\$sync:sg-prune-eq0 \$now {max-age: '20d'}]]]\n" +
		"      [= \$h [\$env:write-line [\$sync:sg-prune-eq-ld \$now {} true]]]\n" +
		"      [= \$i [\$env:write-line [\$sync:sg-prune-eq-ld \$now {max-entries: 120} true]]]\n" +
		"      [= \$j [\$env:write-line [\$sync:sg-prune-eq-ld \$now {max-age: '20d'} true]]]\n" +
		"      [= \$k [\$env:write-line [\$sync:sg-prune-eq-ld \$now {max-entries: 40, max-age: '25d'} true]]]\n" +
		"  [\$env:write-line [\$sync:sg-prune-eq-ld \$now {max-entries: 120} false]]]\n") or {
		panic(err)
	}
	r := os.execute('CX_NATIVE=0 ${sg_cx()} --allow-read --allow-env ${prog} 2>&1')
	eqs := r.output.split_into_lines().filter(it.starts_with('EQ '))
	assert eqs.len == 12, 'index-seg: four bounds over a second run, three over a first, five over a loaded index, twelve EQ lines: ${r.output}'
	for e in eqs {
		assert e.starts_with('EQ true '), 'index-seg: the plan keeps what horizon-prune keeps: ${e}'
	}
	println('index-seg: ${eqs}')
}

// sync-l75-seg-005 (C6): a run's start reads each segment of the index into
// its map and drops it — no run holds its index as one element. A second run
// of 12,000 over the first's index grows the live heap at most 5 MB from its
// start (the watermark read) to the end of its index commit: the map it loads
// and its walk, not the index as one element beside them. Read in one process,
// each run's growth from its own start (what the first run leaves live is the
// program's, not the run's).
fn test_75_seg_005_the_second_run_holds_no_index_element() {
	if sg_skip() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-indexseg-load-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := sg_lib(dir, {
		's--current':       'start'
		's--tail-known':    'load'
		's--index-commit':  'commit'
	})
	_ := sg_run(lib, 200, false)
	rd := sg_run(lib, 12000, false)
	assert rd.runs.len == 2, 'index-seg: two runs: ${rd.out}'
	assert rd.runs[1].contains('suppressed=12000'), 'index-seg: the second run suppresses all 12000: ${rd.out}'
	lines := rd.out.split_into_lines()
	cut := lines.index(rd.runs[0])
	first := lines[..cut]
	second := lines[cut..]
	// the run's start: its watermark read, the last s--current before its tail read
	// (the test's own sg-shape reads the watermark too, before the run)
	g := fn (ls []string) i64 {
		ps := ls.filter(it.starts_with('PROBE '))
		li := ps.map(it.starts_with('PROBE load ')).index(true)
		assert li > 0, 'index-seg: no load probe after a start probe: ${ps}'
		mut st := i64(-1)
		for p in ps[..li] {
			if p.starts_with('PROBE start ') {
				st = p.fields()[2].i64()
			}
		}
		cs := ps.filter(it.starts_with('PROBE commit '))
		assert st >= 0 && cs.len > 0, 'index-seg: a start and a commit probe: ${ps}'
		return cs[0].fields()[2].i64() - st
	}
	g1 := g(first)
	g2 := g(second)
	println('index-seg: live growth from the run start to the end of the index commit: first run ${g1} B, second ${g2} B (bar 5242880)')
	assert g2 <= 5242880, 'index-seg: the second run grows ${g2} B to the end of its commit (bar 5 MB): it holds its index as one element'
}

// sync-l75-seg-007 (DESIGN-75 rev 7 S14): a run's commit collects once after
// each segment put. The garbage of building a segment and putting it (its
// entries, its text, the store's encode) is collected before the next segment
// is built, not at the next paced cycle; on the 75 row that collection reads
// -1.13 MB of peak RSS (box-p s14p, AG - AP). The test wraps s--index-seg-put
// with a count probe — the completed collections (prof mem-snapshot's
// gc-collections-total, vgc) before and after it, no collection of its own —
// and asserts every segment put of both runs' commits (2,560 records: 20
// segments each) completed at least one. RED on connector main 6f0e272: a
// put collects only when a paced cycle falls inside it.
fn test_75_seg_007_a_collection_after_each_segment_put() {
	if sg_skip() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-indexseg-gc-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := sg_lib(dir, {
		's--index-seg-put': 'gcn:seg'
	})
	rd := sg_run(lib, 2560, false)
	assert rd.runs.len == 2 && rd.runs[0].contains('status=complete records=2560 suppressed=0 '), 'index-seg: the first run creates 2560: ${rd.out}'
	assert rd.gcns.len == 40, 'index-seg: two commits of 2560 entries put 20 segments each, read ${rd.gcns.len} GCN lines: ${rd.out}'
	mut miss := []string{}
	for g in rd.gcns {
		f := g.fields()
		assert f.len == 4 && f[2] != '' && f[3] != '', 'index-seg: the cx reports gc-collections-total (a vgc build): ${g}'
		if f[3].i64() - f[2].i64() < 1 {
			miss << g
		}
	}
	println('index-seg: ${rd.gcns.len - miss.len} of ${rd.gcns.len} segment puts completed a collection')
	assert miss.len == 0, 'index-seg: ${miss.len} of ${rd.gcns.len} segment puts completed no collection (S14: one after each put): ${miss}'
}
