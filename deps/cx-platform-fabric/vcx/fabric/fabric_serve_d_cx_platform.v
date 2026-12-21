module fabric

import os
import time
import code { grant_scope_install, grant_scope_root, net_close_id, net_handle_id, opt_root, refuse_unenforced_grant_scope }
import store
import cx

// `cx fabric-serve --config <path> [--allow-net[=host:port]] [--allow-*]` —
// the cx-fabric SERVED tier (spec/03-approved/xap/fabric.md §13/§19.6, issue #531
// P1): a single-node daemon that mounts named fabrics (journal-backed durable
// streams + transient channels), accepts XSP-AUTH attaches over raw XSP/TCP,
// sequences durable publishes, pushes delivery under the bounded pending
// window, and hosts sticky-exclusive consumer-group assignment with
// liveness-window failover. Rides the store-serve daemon plumbing: the same
// capability flags, listener helpers, graceful-shutdown signals (installed
// ONLY here, never by the lib), and an unauthenticated health/ready probe
// endpoint compatible with `cx store-health --url`.

fn run_fabric_serve(args []string) {
	mut config_path := ''
	mut allow_all := false
	mut allow_caps := []string{}
	mut net_specs := []string{}
	mut read_roots := []string{}
	mut write_roots := []string{}
	mut stdin_tether := false
	mut grant_args := []string{}

	mut i := 0
	for i < args.len {
		arg := args[i]
		if arg == '--allow-all' {
			allow_all = true
			grant_args << arg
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
			grant_args << arg
			rest := arg['--allow-'.len..]
			cap_name := rest.all_before('=')
			if cap_name != '' {
				// #1059: an unenforceable scope suffix refuses here rather
				// than granting the blanket capability behind it.
				refuse_unenforced_grant_scope('cx fabric-serve', arg, cap_name, rest)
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
		if arg.starts_with('--config=') {
			config_path = arg['--config='.len..]
			i++
			continue
		}
		if arg == '--config' {
			if i + 1 >= args.len {
				eprintln('cx fabric-serve: --config needs a path')
				exit(2)
			}
			config_path = args[i + 1]
			i += 2
			continue
		}
		eprintln('cx fabric-serve: unknown arg "${arg}"')
		exit(2)
	}
	if config_path == '' {
		eprintln('cx fabric-serve: --config <path> is required')
		exit(2)
	}

	src := os.read_file(config_path) or {
		eprintln('cx fabric-serve: read ${config_path}: ${err}')
		exit(2)
	}
	cfg := parse_fabric_service_config(src) or {
		eprintln('cx fabric-serve: ${err}')
		exit(2)
	}

	// Capabilities — deny-by-default (security.md §3): binding sockets needs
	// `net`; file-backed journals need read/write at store's effect points.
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

	// cx-platform-fabric#11: a headroom that does not scale with the threads
	// that allocate (the publishers' readers) — set before a hosted store
	// daemon starts, so its heap is paced the same
	fabric_serve_gc_pacing()

	// [store config=…]: the node's store daemon in this process (one process
	// a node), started before the fabrics mount on it
	hosting := cfg.store_config != ''
	if hosting {
		// the one heap paced for the store's shape too (fs_hosted_headroom)
		fabric_serve_hosted_gc_pacing()
		// and its GOGC term (fs_hosted_gc_percent)
		fabric_serve_hosted_gc_percent()
		fabric_serve_host_store(cfg.store_config, grant_args) or {
			eprintln('cx fabric-serve: [store]: ${err.msg()}')
			exit(2)
		}
	}
	mut srv := fabric_serve_open(cfg, hosting) or {
		eprintln('cx fabric-serve: ${err}')
		exit(1)
	}
	// TLS reuses the store-serve identity plumbing (#180: PEM content — file
	// path or ${env:VAR}-injected — read once, in-memory).
	mut tls_cert := ''
	mut tls_key := ''
	mut tls_ca := ''
	if t := cfg.tls {
		tls_cert = store.svc_load_pem(t.cert) or {
			eprintln('cx fabric-serve: TLS cert: ${err.msg()}')
			exit(1)
		}
		tls_key = store.svc_load_pem(t.key) or {
			eprintln('cx fabric-serve: TLS key: ${err.msg()}')
			exit(1)
		}
		if t.ca != '' {
			tls_ca = store.svc_load_pem(t.ca) or {
				eprintln('cx fabric-serve: TLS ca: ${err.msg()}')
				exit(1)
			}
		}
	}
	bind_url := if _ := cfg.tls { 'tls://${cfg.bind}' } else { 'tcp://${cfg.bind}' }
	server := if _ := cfg.tls {
		store.svc_listen_tls(bind_url, tls_cert, tls_key, tls_ca)
	} else {
		store.svc_listen(bind_url)
	}
	if store.svc_is_err(server) {
		eprintln('cx fabric-serve: bind ${bind_url}: ${store.svc_err_text(server)}')
		exit(1)
	}
	// the shutdown signals' listeners are process-wide: a hosted store
	// installs them for its own; fabric then closes its listeners itself
	if !hosting {
		store.svc_install_shutdown_signals(server, cfg.drain_ms)
	}
	if stdin_tether {
		store.svc_install_stdin_tether('cx fabric-serve')
	}
	// #28: the tenure holders wake on SIGTERM / SIGINT (after the store's
	// handler, which sets the flag every other loop reads)
	fs_tenure_wake_install()

	// Optional unauthenticated health/ready listener (§13: only
	// health/capabilities unauthenticated). Registered with the shutdown
	// watcher beside the main listener so a signal unblocks BOTH accepts.
	if cfg.health != '' {
		health := store.svc_listen('tcp://${cfg.health}')
		if store.svc_is_err(health) {
			eprintln('cx fabric-serve: bind health ${cfg.health}: ${store.svc_err_text(health)}')
			exit(1)
		}
		if hosting {
			spawn fabric_serve_hosted_close(health, cfg.drain_ms)
		} else {
			store.svc_register_grpc_listener(health)
		}
		spawn fabric_serve_health_loop(mut srv, health)
	}
	if hosting {
		spawn fabric_serve_hosted_close(server, cfg.drain_ms)
	}

	spawn fabric_liveness_sweeper(mut srv)
	// #636: the retention sweeper evaluates per-stream hot windows and drives
	// the #640 rotation. Returns immediately when no policy is configured.
	spawn fabric_retention_sweeper(mut srv)

	mut names := []string{}
	for m in cfg.mounts {
		// #644: never print the raw store URL — a cx-store:// mount carries its
		// bearer token in the userinfo, and a banner is log-retained forever.
		names << '${m.name} (tenant ${m.tenant}, ${store.store_url_redact_userinfo(m.store_url)})'
	}
	policy := if cfg.mutual { 'mutual' } else { 'floor (${cfg.floor})' }
	eprintln('cx fabric-serve: listening on ${bind_url} — ${cfg.mounts.len} fabric(s): ${names.join(', ')}; policy ${policy}; pending-window ${cfg.pending_window}; liveness ${cfg.liveness_ms}ms')
	store.svc_sd_notify_ready()
	store.svc_sd_watchdog_start()

	fabric_serve_accept_loop(mut srv, server, store.svc_shutdown_requested)
	fabric_serve_shutdown(mut srv)
	eprintln('cx fabric-serve: drained, exiting cleanly')
}

// fabric_serve_host_store starts the store-serve verb on `config` on a thread
// of this process with the grants fabric-serve was given (one process a node,
// fabric.md §10.1). The store daemon's own refusals end the process as they
// end store-serve's.
fn fabric_serve_host_store(config string, grants []string) ! {
	for v in code.cli_verbs() {
		if v.name == 'store-serve' {
			mut a := ['--config', config]
			a << grants
			spawn fabric_serve_run_verb(v.run, a)
			return
		}
	}
	return error('this cx has no store-serve verb to host')
}

fn fabric_serve_run_verb(run fn ([]string), args []string) {
	run(args)
}

// fs_hosted_open_ms: how long fabric-serve retries mounting its fabrics on a
// store it hosts while that store comes up (elects, reads its placement)
const fs_hosted_open_ms = i64(120000)

// fabric_serve_open mounts the fabrics; on a hosted store it retries until the
// store answers, up to fs_hosted_open_ms
fn fabric_serve_open(cfg FabricServiceConfig, hosting bool) !&FabricServer {
	if !hosting {
		return new_fabric_server(cfg)
	}
	deadline := fs_now_ms() + fs_hosted_open_ms
	for {
		srv := new_fabric_server(cfg) or {
			if fs_now_ms() >= deadline {
				return err
			}
			time.sleep(250 * time.millisecond)
			continue
		}
		return srv
	}
	return error('unreachable')
}

// fabric_serve_hosted_close closes one of fabric's listeners once a shutdown
// signal has been seen and the drain grace has passed — the hosted store's
// signal watcher closes only the listeners it registered
fn fabric_serve_hosted_close(listener cx.Node, drain_ms i64) {
	for !store.svc_shutdown_requested() {
		time.sleep(50 * time.millisecond)
	}
	time.sleep(drain_ms * time.millisecond)
	id := net_handle_id(listener) or { return }
	net_close_id(id)
}
