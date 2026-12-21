# `reference/acme` — the one example connector, end to end

**Spec:** [`connector.md`](../../spec/03-approved/platform/connector.md) §13.
**Decisions:** RULED 728-CK-1 … 728-CK-10, 1085-e.

CX owns the **protocols and connection methods** and the **kit**. It ships
**one** example connector, end to end, against an in-tree mock endpoint — and
nothing else. A CRM, a ticketing API, a mail provider's proprietary API and a
directory graph are the consumer's, built on CX's protocol modules and this
kit. That is not a deferral: it is invariant **I-9**, and this package is its
worked demonstration.

## What is here

| File | What it is |
|---|---|
| `acme.feature.cxd` | the feature document — nouns, verbs, and the two `[gateway]` rows that ARE its transports (CK-2). No `base-url=`, no credential, no retry policy, no schedule |
| `acme.cx` | the whole of the code: **two defs**. `apply` delegates to the kit; `readout` folds what was ingested |
| `acme.deployment.cxd` | the deployment binding — the base URL, the credential HANDLE, the two budgets, the retry envelope, the timeout, the token skew (§4.6) |
| `acme.mock.cx` | the in-tree `[?http-service]` on loopback the connector speaks to (§13.1) |
| `acme.live.cx` | the deployment host's work, written out: resolve, bind the audit sink, open, and drive every mechanism |

`vcx/tests/connector_live_test.v` boots the mock, runs the driver against it
and asserts the answers §13.3's right-hand column names.

## The sentence this package exists to make true

> **A connector is a declaration plus two defs.**

Everything else — the machine token and its cadence, the cursor walk and its
four stop reasons, the `Link` walk, the 429 with its `Retry-After`, the
per-tenant window, the retry ladder and its backoff, the bounded schema
discovery, and one audit record per outbound call — is the engine's. There is
no retry code in `acme.cx`, no sleep, no token bucket and no cursor arithmetic,
because a connector author writes none of it (I-4).

## The three lines a reviewer should check

1. **No credential value appears in either document.** `credential=` is a
   handle; it names where the value lives. A value in a feature document or a
   gateway row refuses `CXER6310` at validate and again at open — two
   processes, two checks — and a gateway declaring a scheme with no binding
   refuses `CXER6309` at BOOT (§4.2).
2. **No base URL appears in the feature.** Sandbox and production are one
   package and two deployments (I-2). A feature document carrying one could
   not be installed twice.
3. **`create-contact` declares `idempotent=false`, and nothing inferred it.**
   The vendor documents no idempotency key, so a person who read the
   documentation set the attribute. A kit that inferred idempotency from
   RFC 9110 would re-POST a charge because a specification and an endpoint
   disagreed (§5.4, CK-4b).

## Running it by hand

```sh
# terminal 1 — the mock
CX_ACME_PORT=25501 CX_ACME_STATE=/tmp/cx-acme-mock vcx/target/cx \
  --allow-read --allow-write --allow-net --allow-env --allow-clock \
  reference/acme/acme.mock.cx

# terminal 2 — the connector
CX_ACME_PORT=25501 \
PROD=acme-secret EVENTS=acme-bearer \
vcx/target/cx --allow-read --allow-write --allow-clock --allow-env \
  --allow-net=127.0.0.1:25501 reference/acme/acme.live.cx
```

A bare `--allow-net` does not reach loopback or a private range
(`net.md` §4.5), so the grant is **scoped to the mock** — which is the same
thing a deployment pointing a connector at an internal system must do
(§11, the `net` row).

The two handles resolve through cx-platform/secrets' one resolve seam (RULED:
SEC-1; connector.md §4.2 step 3): the host's `[deployment [runtime [secrets
[provider name=acme kind=env]]]]` row is the development profile's env provider,
whose handle `handle:acme/prod` names the variable `PROD`, and the deployment's
`[authz]` grant lets `cx-platform/connector` resolve `handle:acme/…`. The value
is never in a document and never rendered, and it needs no `--allow-secret-reveal`:
the transport consumes it on the wire (cxdm.md §12.3; RULED: SEC-1, Letter 34.3). A served deployment holds its credentials in a `sealed`
provider instead.
