// audit_keep_scan_55_test.v — https://github.com/cx-home/cx-platform-connector/issues/55 P2
// (pc55-p2b): the kept audit record of a node-less frame read off its text (audit_kept_scan)
// is the record the parse builds (audit_kept_of), its lazily built strip is the parse's strip,
// and a text outside the scan's class is declined (the parse answers it).
module store

import cx
import code { render_canonical }

fn aks_kept_pair(text string) ?(AuditKept, AuditKept) {
	mut m1 := AuditAtMemo{}
	mut m2 := AuditAtMemo{}
	k := audit_kept_scan(7, text, mut m1)?
	full := audit_kept_of(7, jrn_run_parse_text(text), mut m2)
	return k, full
}

const aks_events = [
	"[audit module=sso action=:login actor='principal:dana' authority='d-1' subject='/sso/p13/session/7' decision=:permit at='2026-09-08T00:00:07Z' [detail [login method=:saml]]]",
	"[audit module=connector action=:outbound actor='service:d-bus-connector' authority='binding:d-bus/tenant-17' subject='bus://order-events/publish-order' decision=:announced at='2026-12-10T04:00:07.120Z' [detail [outbound gateway=d-bus verb=publish attempts=1 tenant=tenant-17 [bus stream=order-events op=publish-order seq=7]]]]",
	"[audit module=mailbox action=:append actor='service:mx' authority='boot' subject='mail://box/3' decision=:applied at='2026-12-07T23:00:03Z' [detail [appended uid=3]]]",
	"[audit module=flow action=:confirm actor=gw1 authority=boot decision=:applied extra=5 at='2026-12-07T23:00:02Z']",
	'[audit module=sso action=:login actor="principal:o\'brien" authority=boot subject=s decision=:deny at=\'2026-09-08T00:00:01Z\' [detail [login method=:saml]]]',
]

fn test_scan_reads_the_canonical_texts_as_the_parse_55() {
	mut scanned := 0
	for src in aks_events {
		n := cx.parse_data_node(src) or { panic('the source does not parse: ${src}') }
		t, _ := jrn_run_payload(n) or { panic('no payload for ${src}') }
		k, full := aks_kept_pair(t) or {
			println('declined: ${t.trim_space()}')
			continue
		}
		assert full.ok, 'the parse reads an audit record: ${t}'
		assert audit_kept_same(k, full), 'scan ${k.module}|${k.act}|${k.actor}|${k.authority}|${k.subject}|${k.dec}|${k.ms} vs parse ${full.module}|${full.act}|${full.actor}|${full.authority}|${full.subject}|${full.dec}|${full.ms} for ${t}'
		// the strip a window answers, built from the text when first asked
		h := AuditHit{
			r:      &k
			stream: 's'
		}
		st := audit_kept_strip(-1, h)
		assert render_canonical(st) == render_canonical(full.strip), 'the strips differ for ${t}'
		scanned++
	}
	// the four events with no quote inside a value are the scan's class
	assert scanned == 4, 'scanned ${scanned} of ${aks_events.len}'
}

fn test_scan_declines_outside_its_class_55() {
	for t in [
		"[audit module=sso actor=\"o'brien\"]\n",
		'[audit module=sso module=x]\n',
		'[audit module=1.5]\n',
		'[audit module=007]\n',
		'[auditx module=sso]\n',
		"[audit module='a\\'b']\n",
		"[audit module=sso 'text']\n",
		'[audit module=:true]\n',
		'[audit module=true]\n',
		'[audit module=2026-09-08]\n',
		'[audit module=sso',
		'[audit subject=/ x=1]\n',
		'[audit subject=//a"b]\n',
	] {
		mut m := AuditAtMemo{}
		if k := audit_kept_scan(1, t, mut m) {
			assert false, 'scanned ${t}: module=${k.module}'
		}
	}
}

fn test_scan_reads_ints_and_missing_attrs_as_the_parse_55() {
	for t in [
		'[audit module=42 action=:a]\n',
		'[audit module=0 actor=x]\n',
		'[audit]\n',
		'[audit decision=:permit\n  [detail]\n]\n',
		'[audit subject=/sso/p13/session/7 actor=principal:dana]\n',
	] {
		k, full := aks_kept_pair(t) or { panic('declined ${t}') }
		assert audit_kept_same(k, full), 'scan ${k.module}|${k.act}|${k.actor}|${k.dec}|${k.ms} vs parse ${full.module}|${full.act}|${full.actor}|${full.dec}|${full.ms} for ${t}'
	}
}
