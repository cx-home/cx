module store

import os
import net.http
import cx
import code { grant_scope_install, grant_scope_root, opt_root, refuse_unenforced_grant_scope }

// `cx store-serve --config <path> [--allow-net[=host:port]]` — the Phase-2
// single-node store service daemon (#105). Loads + validates a CX config
// (cxstore.service.cx), opens the store mount, binds the listener, and runs the
// multi-threaded accept loop (run_serve_loop) until SIGTERM/SIGINT, then
// drains gracefully (§2.5).
//
// Graceful-shutdown signal handling is provided by the lib as opt-in functions
// (svc_install_shutdown_signals / svc_shutdown_requested), invoked
// ONLY here — the lib never installs signal handlers automatically, so a binding
// loading libcx never hijacks SIGTERM.

fn run_store_serve(args []string) {
	mut config_path := ''
	mut allow_all := false
	mut allow_caps := []string{}
	mut net_specs := []string{}
	mut read_roots := []string{}
	mut write_roots := []string{}
	mut stdin_tether := false
	// cx-private#2036 slice S7: --init / --join <xsp url> [--join-token-env NAME]
	mut node_init := false
	mut join_peer := ''
	mut join_token_env := ''
	mut k8s_pod := false
	mut operator := false

	mut i := 0
	for i < args.len {
		arg := args[i]
		if arg == '--allow-all' {
			allow_all = true
			i++
			continue
		}
		if arg == '--exit-on-stdin-eof' {
			// #648: spawner-tethered lifetime — drain gracefully when stdin
			// reaches EOF (the harness holds a pipe; its death closes it).
			stdin_tether = true
			i++
			continue
		}
		if arg.starts_with('--allow-') {
			rest := arg['--allow-'.len..]
			cap_name := rest.all_before('=')
			if cap_name != '' {
				// #1059: an unenforceable scope suffix refuses here rather
				// than granting the blanket capability behind it.
				refuse_unenforced_grant_scope('cx store-serve', arg, cap_name, rest)
				if r := opt_root(grant_scope_root(cap_name, rest, 'read')) { read_roots << r }
				if w := opt_root(grant_scope_root(cap_name, rest, 'write')) { write_roots << w }
				allow_caps << cap_name
				if cap_name == 'net' && rest.contains('=') {
					net_specs << rest.all_after('=')
				}
			}
			i++
			continue
		}
		if arg == '--init' {
			node_init = true
			i++
			continue
		}
		if arg == '--k8s-pod' {
			k8s_pod = true
			i++
			continue
		}
		if arg == '--operator' {
			operator = true
			i++
			continue
		}
		if arg == '--join' || arg == '--join-token-env' {
			if i + 1 >= args.len {
				eprintln('cx store-serve: ${arg} needs a value')
				exit(2)
			}
			if arg == '--join' {
				join_peer = args[i + 1]
			} else {
				join_token_env = args[i + 1]
			}
			i += 2
			continue
		}
		if arg.starts_with('--config=') {
			config_path = arg['--config='.len..]
			i++
			continue
		}
		if arg == '--config' {
			if i + 1 >= args.len {
				eprintln('cx store-serve: --config needs a path')
				exit(2)
			}
			config_path = args[i + 1]
			i += 2
			continue
		}
		eprintln('cx store-serve: unknown arg "${arg}"')
		exit(2)
	}
	// Capabilities — deny-by-default (security.md §3). Serving binds a socket, so
	// `net` must be granted (--allow-net[=host:port] or --allow-all). Set before
	// --k8s-pod's entry, which reads its peer over the network.
	if allow_all {
		code.caps_set_all()
	} else {
		code.caps_set_list(allow_caps) or {
			eprintln('cx: ${err.msg()}')
			exit(2)
		}
		if net_specs.len > 0 {
			code.caps_set_net_hosts(net_specs)
		}
		grant_scope_install(read_roots, write_roots)
	}
	if operator {
		// cx-private#2036 S7: the operator loop in place of a daemon (its own
		// word is `cx store-operator`; --operator stays for a chart or image
		// that names it)
		store_operator_run(os.environ()) or {
			eprintln('cx store-serve: --operator: ${err.msg()}')
			exit(2)
		}
		exit(0)
	}
	if k8s_pod {
		// cx-private#2036 S7 piece 5: the Helm chart's pod entry plans the
		// config and --init or --join from the pod and its PVC
		if config_path != '' || node_init || join_peer != '' {
			eprintln('cx store-serve: --k8s-pod plans the config, --init and --join itself; drop them')
			exit(2)
		}
		ks := store_k8s_pod_entry(os.environ()) or {
			eprintln('cx store-serve: --k8s-pod: ${err.msg()}')
			exit(2)
		}
		config_path = ks.config_path
		node_init = ks.init
		join_peer = ks.join_peer
		if ks.join_peer != '' {
			join_token_env = ks.token_env
		}
	}
	if config_path == '' {
		eprintln('cx store-serve: --config <path> is required')
		exit(2)
	}
	if node_init && join_peer != '' {
		eprintln('cx store-serve: --init starts a cluster and --join joins one; not both')
		exit(2)
	}

	// cx-platform-store#113: CX_STRICT_FALLBACK's server meaning, set once before any store
	// opens or listener accepts — a statement that falls back writes its `cx: fell back:` line
	// and the walker answers it. The batch meaning (exit 3, after fflush(NULL)) ended every
	// session with the server, and under --exit-on-stdin-eof waited on stdin's lock, held by
	// the tether's read, until the drain (core fused_strict.v).
	g_fused_strict_report = true

	src := os.read_file(config_path) or {
		eprintln('cx store-serve: read ${config_path}: ${err}')
		exit(2)
	}
	cfg := parse_service_config(src) or {
		eprintln('cx store-serve: ${err}')
		exit(2)
	}

	// Single-store-per-daemon: multi-store-in-one-daemon needs a store-name
	// path extension (client + server + the approved protocol), paired with
	// tenant routing in the authZ sub-area. Fail honestly rather than silently
	// serve one of several configured mounts.

	// Open every mount; requests route by store-name (sole-store form when one).
	mut mounts := map[string]cx.Node{}
	mut names := []string{}
	for m in cfg.stores {
		h := svc_open_mount(m)
		if svc_is_err(h) {
			eprintln('cx store-serve: open store ${m.name} (${m.url}): ${svc_err_text(h)}')
			exit(1)
		}
		mounts[m.name] = h
		// store.md §6.6a (cx-platform-store#108): the visit `col-warm=true` made at the open
		if wl := svc_col_warm_line(m.name, h) {
			eprintln('cx store-serve: ${wl}')
		}
		// #644: redact userinfo — a mount URL may carry user:pass
		// and a banner is log-retained forever.
		names << '${m.name} (${store_url_redact_userinfo(m.url)})'
	}

	// #180: thread the TLS cert/key PEM into the listener (they were parsed then
	// discarded). Read the PEM (file path or ${env:VAR}-injected content) once and
	// reuse for both the store HTTP plane and gRPC listeners; a read failure fails fast.
	mut tls_cert := ''
	mut tls_key := ''
	mut tls_ca := ''
	if t := cfg.tls {
		tls_cert = svc_load_pem(t.cert) or {
			eprintln('cx store-serve: TLS cert: ${err.msg()}')
			exit(1)
		}
		tls_key = svc_load_pem(t.key) or {
			eprintln('cx store-serve: TLS key: ${err.msg()}')
			exit(1)
		}
		if t.ca != '' {
			tls_ca = svc_load_pem(t.ca) or {
				eprintln('cx store-serve: TLS ca: ${err.msg()}')
				exit(1)
			}
		}
	}
	bind_url := if _ := cfg.tls { 'tls://${cfg.bind}' } else { 'tcp://${cfg.bind}' }
	server := if _ := cfg.tls {
		svc_listen_tls(bind_url, tls_cert, tls_key, tls_ca)
	} else {
		svc_listen(bind_url)
	}
	if svc_is_err(server) {
		eprintln('cx store-serve: bind ${bind_url}: ${svc_err_text(server)}')
		exit(1)
	}

	svc_install_shutdown_signals(server, cfg.drain_ms)
	if stdin_tether {
		svc_install_stdin_tether('cx store-serve')
	}

	// gRPC (decision 2b): opt-in second listener on its own addr, bound BEFORE
	// the ServeContext so the #251 reloader can rotate BOTH TLS listeners.
	mut grpc_server := cx.mk_scalar_node(cx.ScalarNode{})
	mut grpc_bound := false
	if cfg.grpc.enabled {
		grpc_url := if _ := cfg.tls { 'tls://${cfg.grpc.addr}' } else { 'tcp://${cfg.grpc.addr}' }
		grpc_server = if _ := cfg.tls {
			svc_listen_tls(grpc_url, tls_cert, tls_key, tls_ca)
		} else {
			svc_listen(grpc_url)
		}
		if svc_is_err(grpc_server) {
			eprintln('cx store-serve: bind gRPC ${grpc_url}: ${svc_err_text(grpc_server)}')
			exit(1)
		}
		// #211: register the gRPC listener so the shutdown watcher closes it too
		// (unblocking its accept) and its in-flight streams drain rather than being
		// severed on exit.
		svc_register_grpc_listener(grpc_server)
		grpc_bound = true
		eprintln('cx store-serve: gRPC listening on ${grpc_url} (store-wire parity, ${cfg.query_pool} workers)')
	}

	// XSP store-profile listener (I5 stream 4 W3): opt-in third listener on its
	// own addr, bound BEFORE the ServeContext like gRPC so both extra listeners
	// exist when the reloader captures the TLS set.
	mut xsp_server := cx.mk_scalar_node(cx.ScalarNode{})
	mut xsp_bound := false
	if cfg.xsp.enabled {
		xsp_url := if _ := cfg.tls { 'tls://${cfg.xsp.addr}' } else { 'tcp://${cfg.xsp.addr}' }
		xsp_server = if _ := cfg.tls {
			svc_listen_tls(xsp_url, tls_cert, tls_key, tls_ca)
		} else {
			svc_listen(xsp_url)
		}
		if svc_is_err(xsp_server) {
			eprintln('cx store-serve: bind XSP ${xsp_url}: ${svc_err_text(xsp_server)}')
			exit(1)
		}
		// register with the shutdown watcher so its accept() unblocks on drain
		// (the #211 lesson, applied at birth).
		svc_register_xsp_listener(xsp_server)
		xsp_bound = true
		eprintln('cx store-serve: XSP store profile listening on ${xsp_url} (responder ${cfg.xsp.identity_did})')
	}

	// cx-private#1844: the Postgres wire listener over store.md §6.6's SQL
	// translation — loopback-only cleartext until the TLS + SCRAM piece.
	mut pg_server := cx.mk_scalar_node(cx.ScalarNode{})
	mut pg_bound := false
	if cfg.pgwire.enabled {
		pg_server = svc_listen('tcp://${cfg.pgwire.addr}')
		if svc_is_err(pg_server) {
			eprintln('cx store-serve: bind pgwire tcp://${cfg.pgwire.addr}: ${svc_err_text(pg_server)}')
			exit(1)
		}
		svc_register_pg_listener(pg_server)
		pg_bound = true
		eprintln('cx store-serve: Postgres wire (SQL facade, store.md §6.6) listening on tcp://${cfg.pgwire.addr} — ${cfg.pgwire.users.len} user(s)')
	}

	// #251 runtime config reload (§2.6): the hot-config box (auth / limits /
	// observability / timeouts / TLS identity) + ONE reload closure shared by
	// SIGHUP and the store-wire/gRPC config-reload op. The box owns the tracer so an
	// observability reload can swap it.
	limiter := new_limiter(cfg.limits) // DoS fairness, default-on
	metrics := new_metrics_registry(code.runtime_version()) // /metrics, scope-gated (6a)
	mut box := new_svc_config_box(cfg, src, tls_cert, tls_key, tls_ca)
	mut tls_nodes := []cx.Node{}
	if _ := cfg.tls {
		tls_nodes << server
		if grpc_bound {
			tls_nodes << grpc_server
		}
		if xsp_bound {
			tls_nodes << xsp_server
		}
	}
	reload_deps := svc_reloader_deps(config_path, limiter, metrics, tls_nodes, mounts)
	xsp_cfg := cfg.xsp
	reload_fn := fn [mut box, reload_deps, xsp_cfg] () ReloadOutcome {
		o := svc_reload_config(mut box, reload_deps)
		// cx-private#2036 slice S7 piece 2: a certificate rotation is a
		// reload, recorded in the placement journal
		if o.applied && 'tls' in o.changed && xsp_cfg.enabled {
			spawn store_node_rotate_note(xsp_cfg, store_cert_fingerprint(box.tls_cert))
		}
		return o
	}
	svc_install_reload_signal(reload_fn) // SIGHUP → reload (systemd ExecReload)

	serve_ctx := ServeContext{
		mounts:          mounts
		limiter:         limiter
		metrics:         metrics
		tracer:          box.snapshot().tracer                  // OTel export off unless [observability [otel enabled=true]]
		read_timeout_ms: cfg.read_timeout_ms                    // #187 per-connection read deadline
		idle_timeout_ms: cfg.idle_timeout_ms                    // #234.1 keep-alive idle timeout
		log_json:        cfg.observability.log_format == 'json' // #207.2
		cfgbox:          box // #251: dispatch resolves the live snapshot per request
		reloader:        reload_fn
		// W6: advertise the profile listener in the bootstrap capabilities
		xsp_addr: if cfg.xsp.enabled { cfg.xsp.addr } else { '' }
		xsp_did:  if cfg.xsp.enabled { cfg.xsp.identity_did } else { '' }
		// S3 (RULED G1a): the gRPC edge's per-call XSP-AUTH runs under the SAME
		// [xsp …] config as the profile listener — one authority calculus.
		xsp_cfg: cfg.xsp
	}
	auth_mode := if cfg.xsp.grants.len > 0 {
		'auth ENFORCED (XSP-AUTH, ${cfg.xsp.grants.len} grant(s))'
	} else {
		'auth OPEN — no [xsp [grants …]] configured, anonymous full access (configure grants for production)'
	}

	// Spawned on its own thread so the store-wire accept loop remains the main thread;
	// gRPC reuses the same store pipeline (svc_handle_request) via the dispatch
	// adapter — no logic dup; the shared cfgbox gives it the same live config.
	if grpc_bound {
		grpc_queue := if cfg.query_pool > 0 { cfg.query_pool * 4 } else { 16 }
		spawn run_grpc_serve_loop(grpc_server, serve_ctx, cfg.query_pool, grpc_queue,
			svc_shutdown_requested)
	}
	// The profile listener drives the SAME op core through the same live
	// ServeContext (mounts + reloader) — one truth, three framings.
	if xsp_bound {
		spawn run_store_xsp_serve_loop(xsp_server, cfg.xsp, serve_ctx, svc_shutdown_requested)
	}
	if node_init || join_peer != '' {
		if !xsp_bound {
			eprintln('cx store-serve: --init / --join need [xsp enabled=true …]')
			exit(2)
		}
		token := if join_token_env != '' { os.getenv(join_token_env) } else { '' }
		if join_token_env != '' && token == '' {
			eprintln('cx store-serve: --join-token-env ${join_token_env} is unset')
			exit(2)
		}
		spawn store_node_join_run(cfg.xsp, NodeJoin{
			init:  node_init
			peer:  join_peer
			token: token
			cert:  store_cert_fingerprint(tls_cert)
		})
	}
	if pg_bound {
		// cx-platform-store#105: the tls-server-end-point binding, once per listener
		mut pg_cbind := []u8{}
		if tls_cert != '' && cfg.pgwire.auth != 'password' {
			cb, why := pg_scram_cbind(tls_cert)
			pg_cbind = cb.clone()
			if cb.len == 0 {
				eprintln('cx store-serve: pgwire: SCRAM-SHA-256-PLUS is not offered — ${why}; SCRAM-SHA-256 alone')
			}
		}
		spawn run_store_pgwire_serve_loop(pg_server, PgwireConfig{
			...cfg.pgwire
			tls_cert:  tls_cert
			tls_key:   tls_key
			tls_cbind: pg_cbind
		}, serve_ctx, svc_shutdown_requested)
	}

	mut state := new_service_state()
	queue := if cfg.query_pool > 0 { cfg.query_pool * 4 } else { 16 }
	eprintln('cx store-serve: listening on ${bind_url} — ${mounts.len} store(s): ${names.join(', ')}, ${cfg.query_pool} workers, ${auth_mode}')
	svc_sd_notify_ready() // systemd Type=notify READY=1 (no-op when not under systemd)
	svc_sd_watchdog_start() // #181: WATCHDOG=1 pings if WatchdogSec is set (no-op otherwise)

	run_serve_loop(server, mut state, serve_ctx, cfg.query_pool, queue, svc_shutdown_requested)
	// #186 defect 4: checkpoint (flush) every mounted store before exit — a final
	// durability barrier on top of the per-op flush, so a graceful shutdown never
	// leaves an unflushed write.
	svc_shutdown_checkpoint(mounts)
	eprintln('cx store-serve: drained, exiting cleanly')
}

// run_store_health is the readiness probe (Docker HEALTHCHECK / systemd / LB):
// `cx store-health --url <ready-url>` exits 0 iff the daemon reports accepting,
// else non-zero. A plain V http client (not the cx-capability-gated path) — it
// is a CLI utility like `cx hash`, not a CX program.
fn run_store_health(args []string) {
	mut url := ''
	mut i := 0
	for i < args.len {
		a := args[i]
		if a.starts_with('--url=') {
			url = a['--url='.len..]
			i++
			continue
		}
		if a == '--url' {
			if i + 1 >= args.len {
				eprintln('cx store-health: --url needs a value')
				exit(2)
			}
			url = args[i + 1]
			i += 2
			continue
		}
		eprintln('cx store-health: unknown arg "${a}"')
		exit(2)
	}
	if url == '' {
		eprintln('cx store-health: --url <ready-url> is required')
		exit(2)
	}
	resp := http.get(url) or {
		eprintln('cx store-health: ${err}')
		exit(1)
	}
	if resp.status_code == 200 && resp.body.contains('[accepting true]') {
		exit(0)
	}
	eprintln('cx store-health: not ready (status ${resp.status_code}): ${resp.body}')
	exit(1)
}

// run_store_operator — `cx store-operator [--allow-*]` (cx-private#2036 S7):
// the operator loop under the grants named, deny-by-default as store-serve
fn run_store_operator(args []string) {
	if why := store_operator_arg_refusal(args) {
		eprintln('cx store-operator: ${why}')
		exit(2)
	}
	mut allow_all := false
	mut allow_caps := []string{}
	mut net_specs := []string{}
	mut read_roots := []string{}
	mut write_roots := []string{}
	for arg in args {
		if arg == '--allow-all' {
			allow_all = true
			continue
		}
		rest := arg['--allow-'.len..]
		cap_name := rest.all_before('=')
		if cap_name == '' {
			continue
		}
		refuse_unenforced_grant_scope('cx store-operator', arg, cap_name, rest)
		if r := opt_root(grant_scope_root(cap_name, rest, 'read')) {
			read_roots << r
		}
		if w := opt_root(grant_scope_root(cap_name, rest, 'write')) {
			write_roots << w
		}
		allow_caps << cap_name
		if cap_name == 'net' && rest.contains('=') {
			net_specs << rest.all_after('=')
		}
	}
	if allow_all {
		code.caps_set_all()
	} else {
		code.caps_set_list(allow_caps) or {
			eprintln('cx: ${err.msg()}')
			exit(2)
		}
		if net_specs.len > 0 {
			code.caps_set_net_hosts(net_specs)
		}
		grant_scope_install(read_roots, write_roots)
	}
	store_operator_run(os.environ()) or {
		eprintln('cx store-operator: ${err.msg()}')
		exit(2)
	}
	exit(0)
}
