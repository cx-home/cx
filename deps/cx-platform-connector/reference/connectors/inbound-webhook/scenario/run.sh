#!/bin/sh
# reference/connectors/inbound-webhook/scenario/run.sh — the inbound-webhook
# connector end to end over a real socket: a SENDER pushing at the route the
# deployment's door mounts, and the kit verifying, deduping, back-pressuring
# and landing (reference/connectors/README.md §2.7, §5.1, §5.2; connector.md
# §3.10; RULED: 1430-f, 1430-e, 1466-a, SEC-1).
#
# THE GRADING UNIT. `make scenarios` here and the front door's
# `verify-examples` run this from its own directory with $CX bound to the
# binary they measured, and it passes when the merged stdout+stderr equals
# expected.txt byte for byte. Each command's exit code is echoed into the
# output, so a refusal is an asserted answer.
#
# THERE IS NO MOCK SYSTEM: the RECEIVER is the deployment itself (README §2.7).
# The SENDER is the `push` function below — `curl`, with the HMAC-SHA256 of
# the exact body bytes computed by `openssl` under the tenant's fixture key and
# carried in the header the gateway declares.
#
# WHAT RUNS
#   1. `cx tools export` over the feature document — the agent surface: two
#      descriptors, the door's receive-order act and the list-deliveries read;
#   2. `cx secrets put` seals the fixture VALUES — from stdin, never argv —
#      of the two sandbox tenants' verification keys and production's one
#      (SEC-1); `cx secrets list` shows handles and nothing else;
#   3. door.cx for tenant-north on 127.0.0.1:PORT — the deployment's own
#      loopback [?http-service], which boots the binding (journal, audit sink,
#      connector:open for the tenant) before it binds, and mounts exactly the
#      declared route. Six pushes: a signed delivery (200, accepted); the SAME
#      delivery again (200, duplicate — it lands nothing); a well-formed MAC
#      made with another key over a body that is not even JSON (401,
#      CXER6328 — refused before anything decodes the body); a POST to a
#      route the feature never declared (404 — it reaches no gateway); a body
#      one byte over the binding's 16 KiB payload bound (413, CXER6323 —
#      measured before it is decoded, and before its MAC is looked at); and a
#      second signed delivery (200, accepted);
#   4. door.cx for tenant-south on another PORT, whose sender window is three a minute:
#      a flood of four — three accepted, and the fourth answered 429 with a
#      Retry-After that is `budget`'s own answer, the function the outbound
#      side is refused by (its value moves with the clock, so the transcript
#      pins only that it lies inside the one-minute window);
#   5. open.cx over the PRODUCTION binding — every boot-time check with no
#      listener (the fragment, the tightened bound, the bound key resolved
#      through the seam): tenant-north opens;
#   6. audit.cx reads the sandbox journal after both doors exited: one record
#      per delivery, whatever became of it, and the landed stream holding each
#      accepted delivery exactly once;
#   7. readout.cx — what an agent reads: the readout's count and the
#      list-deliveries walk over the landed queue — one short drain, :absent.
#
# EACH DOOR'S PORT IS THIS RUN'S OWN (cx-platform-connector#31). A fixed port
# is shared with every other run of this scenario on the box (the front door's
# verify-examples, a clone's `make check`): the second door's bind fails, the
# FIRST run's door answers the readiness probe, and the second run's flood
# spends the first run's window — d-0103 answered 429, three deliveries read
# as two. So each door binds a port picked at random (20000-59999) and moved
# when the bind fails, and answers /__ping__ with this run's NONCE: the
# sender pushes only at a door that answered it.
#
# THE GRANTS ARE EXACT: --allow-net=127.0.0.1:<port> for each door's own
# listener and nothing else — the kit dials nothing (§3.10.7). No document
# carries a value (I-5), and the transcript prints none — only statuses,
# codes, outcomes, ids and counts, never a MAC, a key, a body or an instant.
set -u
CX="${CX:-cx}"
# The two fixture master keys, and the three fixture verification keys: this
# scenario's test values, guarding nothing but its own fixtures.
export CX_SANDBOX_MASTER_KEY=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
export CX_PRODUCTION_MASTER_KEY=1f1e1d1c1b1a191817161514131211100f0e0d0c0b0a09080706050403020100
NORTH_KEY=whsec-north-fixture
SOUTH_KEY=whsec-south-fixture
STATE="$(mktemp -d "${TMPDIR:-/tmp}/inbound-webhook-scenario.XXXXXX")"
NONCE="door-$$-$(basename "$STATE")"
DPID=

say() { printf '%s\n' "${1-}"; }
trap '[ -n "$DPID" ] && kill "$DPID" 2>/dev/null; rm -rf "$STATE" ./var' EXIT

say '$ cx tools export ../inbound-webhook.feature.cxd # the agent surface'
TOOLS="$("$CX" tools export ../inbound-webhook.feature.cxd 2>&1)"
rc=$?
printf '%s\n' "$TOOLS" | grep -o '"readOnlyHint":[a-z]*\|"description":"[^"]*"\|"name":"[^"]*"' |
	awk -F'":' '
		/^"readOnlyHint/ { ro = $2 }
		/^"description/  { d = substr($0, 16, length($0) - 16) }
		/^"name/         { n = substr($0, 9, length($0) - 9); printf "tool %s read-only=%s\n  %s\n", n, ro, d }'
say "exit=$rc"

say
say '$ cx secrets put HANDLE --deployment ...        # the verification keys sealed, each from stdin'
rm -rf ./var && mkdir ./var
seal() { # seal DEPLOYMENT HANDLE VALUE
	printf '%s' "$3" | "$CX" secrets put "$2" --deployment "$1" \
		--allow-read --allow-write --allow-env --allow-random 2>&1
	say "exit=$?"
}
seal ../deploy/sandbox.cx handle:hooks/sandbox/north-signing "$NORTH_KEY"
seal ../deploy/sandbox.cx handle:hooks/sandbox/south-signing "$SOUTH_KEY"
seal ../deploy/production.cx handle:hooks/production/north-signing production-north-fixture

say
say '$ cx secrets list hooks --deployment ../deploy/sandbox.cx   # handles, never a value'
"$CX" secrets list hooks --deployment ../deploy/sandbox.cx --allow-read 2>&1
say "exit=$?"

# Readiness, with a failure arm (#1477): 120 s at 0.2 s a turn, stopping the
# moment THIS run's door answers (its NONCE, #31) or dies. The
# `scenario-wait-ready:` prefix is the daemon-start-under-load signature
# verify-examples re-runs once, serially.
wait_ready() { # wait_ready PID URL LOGFILE — 0 answered, 1 died, 2 never
	i=0
	until [ "$(curl -s -m 1 "$2" 2>/dev/null)" = "$NONCE" ]; do
		if ! kill -0 "$1" 2>/dev/null; then
			return 1
		fi
		i=$((i + 1))
		if [ "$i" -ge "${CX_SCENARIO_READY_TURNS:-600}" ]; then
			say "scenario-wait-ready: door.cx never answered $2"
			cat "$3"
			return 2
		fi
		sleep 0.2
	done
	return 0
}

# pick_port — a port for one door, 20000-59999, from the kernel's randomness.
pick_port() { n="$(od -An -N2 -tu2 /dev/urandom | tr -d ' ')"; echo $((20000 + n % 40000)); }

# door TENANT — boot the deployment's door for one tenant on a port of this
# run's own (PORT, #31), in the background, and wait until it answers. A port
# another process holds fails the bind and the door moves to another (eight
# tries). A refused boot prints its one [boot … refused=] line and exits 1;
# that line IS the answer.
door() {
	tries=0
	while :; do
		PORT="$(pick_port)"
		"$CX" --allow-read --allow-write --allow-env --allow-clock --allow-net="127.0.0.1:$PORT" \
			door.cx ../deploy/sandbox.cx "$1" "$PORT" "$NONCE" > "$STATE/door-$1.log" 2>&1 < /dev/null &
		DPID=$!
		wait_ready "$DPID" "http://127.0.0.1:$PORT/__ping__" "$STATE/door-$1.log"
		case $? in
		0) say "door tenant=$1 listening"; return 0 ;;
		1) wait "$DPID"; rc=$?; DPID=
			if grep -q "binding to 127.0.0.1:$PORT failed" "$STATE/door-$1.log" && [ "$tries" -lt 8 ]; then
				tries=$((tries + 1)); continue
			fi
			cat "$STATE/door-$1.log"; say "exit=$rc"; return 1 ;;
		*) return 2 ;;
		esac
	done
}
stop() { kill "$DPID" 2>/dev/null; wait "$DPID" 2>/dev/null; DPID=; }

# sign KEY FILE — the HMAC-SHA256 of FILE's exact bytes under KEY, in hex: what
# a vendor's sender computes and carries in the declared x-signature header.
sign() { openssl dgst -sha256 -hmac "$1" -r < "$2" | cut -d' ' -f1; }

# push PORT PATH ID SIGNATURE FILE — one delivery; its status, its Retry-After
# when the door wrote one, and the door's answer, on one line.
push() {
	curl -s -m 60 -o "$STATE/answer" -D "$STATE/headers" -w '%{http_code}' -X POST \
		-H "x-delivery-id: $3" -H "x-signature: $4" \
		-H "x-timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)" -H 'Content-Type: application/json' \
		--data-binary "@$5" "http://127.0.0.1:$1$2" > "$STATE/status"
	ra="$(tr -d '\r' < "$STATE/headers" | awk -F': ' 'tolower($1) == "retry-after" { print $2 }')"
	case "$ra" in
	'') RA= ;;
	*) if [ "$ra" -ge 1 ] && [ "$ra" -le 60 ]; then RA=' retry-after=inside-the-window'; else RA=" retry-after=$ra"; fi ;;
	esac
	say "push $3 $2 status=$(cat "$STATE/status")$RA $(cat "$STATE/answer")"
}

printf '%s' '{"type":"order.created","order":"o-77"}' > "$STATE/o-77.json"
printf '%s' '{"type":"order.cancelled","order":"o-78"}' > "$STATE/o-78.json"
printf '%s' 'this is { not json' > "$STATE/garbage.txt"
head -c 16385 /dev/zero | tr '\0' 'a' > "$STATE/over-the-bound.txt"
FORGED="$(sign whsec-rotated-away "$STATE/garbage.txt")"

say
say '$ cx door.cx ../deploy/sandbox.cx tenant-north PORT NONCE   # six pushes at the declared route'
door tenant-north || exit 1
push "$PORT" /hooks/orders d-0001 "$(sign "$NORTH_KEY" "$STATE/o-77.json")" "$STATE/o-77.json"
push "$PORT" /hooks/orders d-0001 "$(sign "$NORTH_KEY" "$STATE/o-77.json")" "$STATE/o-77.json"
push "$PORT" /hooks/orders d-0002 "$FORGED" "$STATE/garbage.txt"
push "$PORT" /hooks/payments d-0003 "$(sign "$NORTH_KEY" "$STATE/o-77.json")" "$STATE/o-77.json"
push "$PORT" /hooks/orders d-0004 "$FORGED" "$STATE/over-the-bound.txt"
push "$PORT" /hooks/orders d-0005 "$(sign "$NORTH_KEY" "$STATE/o-78.json")" "$STATE/o-78.json"
stop

say
say '$ cx door.cx ../deploy/sandbox.cx tenant-south PORT NONCE   # a flood of four against a window of three'
door tenant-south || exit 1
for id in d-0101 d-0102 d-0103 d-0104; do
	push "$PORT" /hooks/orders "$id" "$(sign "$SOUTH_KEY" "$STATE/o-77.json")" "$STATE/o-77.json"
done
stop

say
say '$ cx open.cx ../deploy/production.cx tenant-north  # the production binding, opened: the boot-time checks'
OUT="$("$CX" --allow-read --allow-write --allow-env --allow-clock open.cx ../deploy/production.cx tenant-north 2>&1)"
rc=$?
say "$OUT"
say "exit=$rc"

say
say '$ cx audit.cx ../deploy/sandbox.cx TENANT...   # the sandbox journal, read after the doors exited'
OUT="$("$CX" --allow-read --allow-write audit.cx ../deploy/sandbox.cx tenant-north tenant-south 2>&1)"
rc=$?
printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
say "exit=$rc"

say
say '$ cx readout.cx ../deploy/sandbox.cx TENANT    # what an agent reads: the readout and list-deliveries'
for t in tenant-north tenant-south; do
	OUT="$("$CX" --allow-read --allow-write --allow-env --allow-clock readout.cx ../deploy/sandbox.cx "$t" 2>&1)"
	rc=$?
	printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
	say "exit=$rc"
done

say
say 'exit=0'
