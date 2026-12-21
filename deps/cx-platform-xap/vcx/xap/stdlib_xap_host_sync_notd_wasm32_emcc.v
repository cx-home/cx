module xap

import cx
import code {
	MatchEnv,
	el_attr_str,
	invoke_closure,
	load_module,
	mk_attr,
	mk_elem,
	register_module_members,
	render_canonical,
	time_stdlib_builtin,
}

// stdlib_xap_host_sync_notd_wasm32_emcc.v — the host arms the cadence of a
// deployment's captured sources (RULED: SYNC-6, L55.6 = (a); KIT4-2, KIT4-3;
// the distribution spec §6.3.1, xap.md §8; sync.md §2.6, §4.6, §6.2).
//
// THE ROW. A `[connector feature=F …]` row of the deployment's
// `[runtime [connectors …]]` block may carry `[sync source=G every=D]` or
// `[sync source=G cron='<expr>']` children: the source is the gateway G that
// feature F declares, and the cadence is deployment data — how often a
// vendor tolerates being asked is an operational fact (sync.md §2.6, §4.6),
// so it lives here and never in the package.
//
// AT BOOT, beside the connector rows (xap_host_connectors_boot):
//
//   1. every `[sync]` row is read — one cadence (every= a duration, or cron=
//      a cron expression, never both and never neither), a source= the
//      installed feature declares as a gateway, once per feature, no other
//      attribute, and a host that holds a journal, because the timer is
//      durable over it (sched.md §2.4). Every refusal is LISTED beside the
//      connector rows' own, on the first one's code, as KIT4-3 lists them;
//      a row's own refusal is xap's binding-row code, CXER4852;
//   2. with nothing refused, every source is OPENED — `[$sync:open $host
//      '<F>/<G>' {tenant: …}]` over the booted host context, the one this
//      host serves (one host per tenant, KIT4-2, so the lease's key
//      (deployment, source, tenant) is the host's own). `open` is where
//      sync's own boot refusals live (sync.md §6.2), so they refuse the BOOT,
//      listed the same way, never the first tick;
//   3. at the ARM point — after the listener bound, where nothing left in the
//      boot can refuse — every handle is armed through `sched`:
//      `[$sched:every D tick {name: … durable: <the host journal>}]` or
//      `[$sched:cron E tick {…}]`, named `sync:<deployment>/<F>/<G>`, and the
//      boot report line names the armed timer beside the opened connector.
//      Each tick calls `[$sync:run <handle>]`; a run that refuses is logged,
//      never silent — the run's own record is sync's (sync.md §4.4).
//
// The timer is armed afresh at every boot, under its name: sched replaces a
// live timer of the same name (sched.md §3.2), so the deployment's CURRENT
// cadence is the one that runs — a restore would re-arm the one a previous
// boot persisted.
//
// The work is sync's and sched's, written in CX: the host loads the small
// driver below — only when some row carries a `[sync]`, so a deployment
// without one never loads `cx-platform/sync` — and a driver that fails to
// load or register is the host's internal boot fault, CXER4907 (RULED:
// HOST-2, Letter 33).

struct XapHostSync {
	feature string // F — the [connector feature=] row
	source  string // G — the gateway the row's [sync source=] names
	every   string // the every= duration as written, or ''
	cron    string // the cron= expression, or ''
	timer   string // sync:<deployment>/<F>/<G>
mut:
	every_ms i64
	handle   cx.Node
	state    string // the armed timer's state, after the ARM point
}

fn (s XapHostSync) qual() string {
	return '${s.feature}/${s.source}'
}

fn (s XapHostSync) cadence() string {
	return if s.every != '' { 'every ${s.every}' } else { "cron '${s.cron}'" }
}

const xap_host_sync_attrs = ['source', 'every', 'cron']

const xap_host_sync_driver = "[?lib 'cx-platform/sync' as=cxsync]
[?lib 'cx-stdlib/sched' as=cxsched]
[?lib 'cx-stdlib/time' as=cxtime]
[?lib 'cx-stdlib/log' as=cxlog]

[; open-one — sync.md §6.2's open over the booted host context, for the one
   tenant this host serves; a refusal is answered as the boot's [refusal] row. ]
[?def open-one scope=public impure [returns any] (\$host \$f::string \$g::string)
  [?let [= \$o [\$cxsync:open \$host [\$concat \$f \"/\" \$g] {tenant: [\$string \$host@tenant]}]]
    [?match \$o
      [case [err] [refusal feature=\$f tenant=[\$string \$host@tenant] code=[\$string \$o@code] message=[\$string \$o@message]]]
      [else \$o]]]]

[; tick — one run of the source, sync.md §3.1; a refused run is logged. ]
[?def tick scope=private impure [returns any] (\$s \$q::string)
  [?let [= \$r [\$cxsync:run \$s]]
    [?match \$r
      [case [err] [?let [= \$lg [\$cxlog:warn [\$concat \"cx-xap host: sync \" \$q \" refused its run: \" [\$string \$r@code] \" \" [\$string \$r@message]]]] \$r]]
      [else \$r]]]]

[; arm — the cadence, durable over the host's journal, named for the source. ]
[?def arm scope=public impure [returns any] (\$s \$j \$ms::int \$cron::string \$name::string \$q::string)
  [?if [> \$ms 0]
    [then [\$cxsched:every [\$cxtime:duration-ms \$ms] [?fn () [\$tick \$s \$q]] {name: \$name durable: \$j}]]
    [else [\$cxsched:cron \$cron [?fn () [\$tick \$s \$q]] {name: \$name durable: \$j}]]]]
"

// xap_host_sync_refusal is one `[refusal …]` row of the binding boot's list,
// in KIT4-3's shape, for a `[sync]` row the host itself refuses.
fn xap_host_sync_refusal(feature string, tenant string, msg string) cx.Node {
	return mk_elem('refusal', [mk_attr('feature', feature), mk_attr('tenant', tenant),
		mk_attr('code', xap_err_arg_invalid), mk_attr('message', 'E_XAP_HOST_BINDING_INVALID: ${msg} (distribution spec §6.3.1; sync.md §2.6, §4.6; RULED: SYNC-6)')],
		[])
}

// xap_host_feature_gateways answers the gateway names the installed feature F
// declares in its `[source]` — none when this host installed no F, whose
// connector row the kit's `open` already refuses by name.
fn xap_host_feature_gateways(specs []cx.Node, feature string) ?[]string {
	for sn in specs {
		if !sn.is_element() {
			continue
		}
		spec := sn.element()
		if spec.name != 'feature' || el_attr_str(spec, 'name') != feature {
			continue
		}
		mut names := []string{}
		for src in xap_gc_children(spec, 'source') {
			for g in xap_gc_children(src, 'gateway') {
				names << el_attr_str(g, 'name')
			}
		}
		return names
	}
	return none
}

// xap_host_sync_rows reads one `[connector]` row's `[sync]` children: the
// sources it arms, and the refusals of the rows it does not.
fn xap_host_sync_rows(row cx.Element, deployment string, tenant string, specs []cx.Node, has_journal bool) ([]XapHostSync, []cx.Node) {
	feature := el_attr_str(row, 'feature')
	mut out := []XapHostSync{}
	mut refusals := []cx.Node{}
	mut seen := map[string]bool{}
	gateways := xap_host_feature_gateways(specs, feature)
	for s in xap_gc_children(row, 'sync') {
		source := el_attr_str(s, 'source')
		every := el_attr_str(s, 'every')
		cron := el_attr_str(s, 'cron')
		shown := xap_host_sync_shown(s)
		mut bad := []string{}
		for a in s.attrs {
			if a.name !in xap_host_sync_attrs {
				bad << '${a.name}='
			}
		}
		if bad.len > 0 {
			refusals << xap_host_sync_refusal(feature, tenant, '[connector feature=${feature}]\'s ${shown} carries ${bad.join(' ')}, which no [sync] row carries — the row is [sync source= every=|cron=]: the gateway it captures and one cadence')
			continue
		}
		if source == '' {
			refusals << xap_host_sync_refusal(feature, tenant, '[connector feature=${feature}]\'s ${shown} names no source= — a [sync] row names the gateway of ${feature} it captures')
			continue
		}
		if every == '' && cron == '' {
			refusals << xap_host_sync_refusal(feature, tenant, '[connector feature=${feature}]\'s ${shown} names no cadence — a [sync] row carries every= (a duration) or cron= (a cron expression), armed through sched at boot')
			continue
		}
		if every != '' && cron != '' {
			refusals << xap_host_sync_refusal(feature, tenant, '[connector feature=${feature}]\'s ${shown} names every= and cron= — a source runs on one cadence, one timer per source per tenant, never two')
			continue
		}
		mut every_ms := i64(0)
		if every != '' {
			ens := xap_flow_duration_ns(every) or { i64(0) }
			if ens <= 0 {
				refusals << xap_host_sync_refusal(feature, tenant, '[connector feature=${feature}]\'s ${shown} carries every=`${every}`, which is not a duration (30s, 5m, 1d)')
				continue
			}
			every_ms = ens / 1_000_000
			if every_ms <= 0 {
				refusals << xap_host_sync_refusal(feature, tenant, '[connector feature=${feature}]\'s ${shown} carries every=`${every}`, below the millisecond a timer is armed in')
				continue
			}
		} else {
			parsed := time_stdlib_builtin('time-parse-cron', [xap_str(cron), xap_str('UTC'),
				mk_elem('map', [], [])]) or { mk_elem('err', [mk_attr('message', err.msg())], []) }
			if xd_is_err(parsed) {
				refusals << xap_host_sync_refusal(feature, tenant, '[connector feature=${feature}]\'s ${shown} carries cron=`${cron}`, which is not a cron expression: ${xd_err_message(parsed)}')
				continue
			}
		}
		if gs := gateways {
			if source !in gs {
				declared := if gs.len == 0 { 'no gateway' } else { 'the gateway(s) ${gs.join(', ')}' }
				refusals << xap_host_sync_refusal(feature, tenant, '[connector feature=${feature}]\'s ${shown} names a source feature ${feature} does not declare — its [source] declares ${declared}')
				continue
			}
		}
		if source in seen {
			refusals << xap_host_sync_refusal(feature, tenant, '[connector feature=${feature}] carries [sync source=${source}] twice — one timer per source per tenant')
			continue
		}
		seen[source] = true
		if !has_journal {
			refusals << xap_host_sync_refusal(feature, tenant, '[connector feature=${feature}]\'s ${shown} is armed durably over the host\'s journal, and this host holds no journal — bind one with [runtime [journal …]] (sched.md §2.4; the source\'s watermark lives there too, sync.md §2.4)')
			continue
		}
		out << XapHostSync{
			feature:  feature
			source:   source
			every:    every
			cron:     cron
			timer:    'sync:${deployment}/${feature}/${source}'
			every_ms: every_ms
		}
	}
	return out, refusals
}

// xap_host_sync_merge lists every refusal of the binding boot in the document's
// row order: each [connector] row's own refusal, as the kit's `open` answered
// it, then its [sync] rows'.
fn xap_host_sync_merge(rows []cx.Element, conn []cx.Node, syncs [][]cx.Node) []cx.Node {
	mut out := []cx.Node{}
	mut ci := 0
	for i, r in rows {
		f := el_attr_str(r, 'feature')
		if ci < conn.len && el_attr_str(conn[ci].element(), 'feature') == f {
			out << conn[ci]
			ci++
		}
		out << syncs[i]
	}
	for ci < conn.len {
		out << conn[ci]
		ci++
	}
	return out
}

// xap_host_binding_refused is the boot's answer to a listed refusal set: the
// first refusal's own code, carrying every `[refusal …]` row (KIT4-3).
fn xap_host_binding_refused(refusals []cx.Node) cx.Node {
	first := refusals[0].element()
	mut words := []string{}
	for r in refusals {
		re := r.element()
		words << '${el_attr_str(re, 'feature')} for ${el_attr_str(re, 'tenant')}: ${el_attr_str(re,
			'code')} ${el_attr_str(re, 'message')}'
	}
	msg := if refusals.len == 1 {
		el_attr_str(first, 'message')
	} else {
		'E_XAP_HOST_BINDING_REFUSED: ${refusals.len} connector bindings refuse at boot — ${words.join('; ')} (connector.md §4.2, §4.6)'
	}
	return mk_elem('err', [mk_attr('code', el_attr_str(first, 'code')), mk_attr('message', msg)],
		refusals)
}

// xap_host_sync_open is step 2: the driver loaded once, every source opened
// over the booted context. Answers the listed refusals, or none with every
// handle held on the host.
fn xap_host_sync_open(mut h XapHost, booted cx.Node, syncs []XapHostSync, mut env MatchEnv) ?cx.Node {
	prefix := 'xap-host-sync-${h.rt_id}'
	mod := load_module(xap_host_sync_driver, 'xap-host-sync:${h.rt_id}', mut env.state.module_table) or {
		return xap_flow_host_fault('the host\'s sync driver failed to load: ${err.msg()}')
	}
	register_module_members(mod, prefix, none, mut env) or {
		return xap_flow_host_fault('the host\'s sync driver failed to register: ${err.msg()}')
	}
	open := xap_member('${prefix}:open-one', env) or {
		return xap_flow_host_fault('the host\'s sync driver registered no open-one')
	}
	mut held := []XapHostSync{}
	mut refusals := []cx.Node{}
	for s in syncs {
		o := invoke_closure(open, [booted, xap_str(s.feature), xap_str(s.source)], mut env) or {
			return xap_flow_host_fault('the host\'s sync driver failed to open ${s.qual()}: ${err.msg()}')
		}
		if o.is_element() && o.element().name == 'refusal' {
			refusals << o
			continue
		}
		if xd_is_err(o) {
			return o
		}
		mut t := s
		t.handle = o
		held << t
	}
	if refusals.len > 0 {
		return xap_host_binding_refused(refusals)
	}
	h.syncs = held
	h.sync_prefix = prefix
	return none
}

// xap_host_sync_arm is step 3, at the ARM point: each held source armed
// through sched on the boot fiber, and the boot report line naming the armed
// timer beside the opened connector.
fn xap_host_sync_arm(mut h XapHost, mut env MatchEnv) {
	if h.syncs.len == 0 {
		return
	}
	tenant := el_attr_str(h.ctx.element(), 'tenant')
	jrn := xap_flow_host_journal(h) or {
		eprintln('cx-xap host: sync — no source armed: ${err.msg()}')
		return
	}
	arm := xap_member('${h.sync_prefix}:arm', env) or {
		eprintln('cx-xap host: sync — no source armed: the host\'s sync driver registered no arm')
		return
	}
	for i, s in h.syncs {
		// CK-10 (cx-private#747): the timer is armed under this feature's
		// network reach, and sched fires every tick under the narrowing it
		// was armed under — the ingest runs denied every other feature's host.
		reach_prev := xap_host_reach_push(h.feat_net_denies, s.feature)
		t := invoke_closure(arm, [s.handle, jrn, cx.mk_int(s.every_ms), xap_str(s.cron),
			xap_str(s.timer), xap_str(s.qual())], mut env) or {
			xap_host_reach_pop(reach_prev)
			eprintln('cx-xap host: connector ${s.feature} opened for ${tenant} — sync ${s.qual()} NOT armed: ${err.msg()}')
			continue
		}
		xap_host_reach_pop(reach_prev)
		if xd_is_err(t) || !t.is_element() || t.element().name != 'timer' {
			eprintln('cx-xap host: connector ${s.feature} opened for ${tenant} — sync ${s.qual()} NOT armed: ${render_canonical(t).trim_space()}')
			continue
		}
		state := el_attr_str(t.element(), 'state')
		h.syncs[i].state = state
		eprintln('cx-xap host: connector ${s.feature} opened for ${tenant} — sync ${s.qual()} armed ${s.cadence()}, timer ${s.timer} ${state}')
	}
}

// xap_host_sync_unorphan keeps the flow runner's boot [restore-report …]
// honest on a host that also arms [sync] sources: a sync timer is durable
// over the SAME journal the runner's `rearm` folds, and `rearm` reports every
// pending intent flow did not arm as an orphan (flow.md §4.15) — but this
// host owns that timer and re-arms it by name at the ARM point, so it is not
// an orphan and is not reported as one.
fn xap_host_sync_unorphan(report cx.Node, names []string) cx.Node {
	if names.len == 0 || !report.is_element() || report.element().name != 'restore-report' {
		return report
	}
	re := report.element()
	mut dropped := 0
	mut items := []cx.Node{}
	for it in re.items {
		if it.is_element() && it.element().name == 'orphaned' {
			mut keep := []cx.Node{}
			for o in it.element().items {
				if o.is_element() && o.element().name == 'orphan'
					&& el_attr_str(o.element(), 'name') in names {
					dropped++
					continue
				}
				keep << o
			}
			if keep.len > 0 {
				items << mk_elem('orphaned', it.element().attrs, keep)
			}
			continue
		}
		items << it
	}
	if dropped == 0 {
		return report
	}
	mut attrs := []cx.Attribute{}
	for a in re.attrs {
		if a.name == 'orphaned' {
			mut na := a
			na.value = cx.sv_int(i64(el_attr_str(re, 'orphaned').int() - dropped))
			attrs << na
		} else {
			attrs << a
		}
	}
	return mk_elem('restore-report', attrs, items)
}

// xap_host_sync_shown renders a `[sync …]` row as the deployment wrote it, for
// a refusal to name (every= is read as a ::duration, which the canonical form
// would spell back typed).
fn xap_host_sync_shown(s cx.Element) string {
	mut parts := ['sync']
	for a in s.attrs {
		v := el_attr_str(s, a.name)
		parts << if v.contains(' ') || v == '' { "${a.name}='${v}'" } else { '${a.name}=${v}' }
	}
	return '[${parts.join(' ')}]'
}
