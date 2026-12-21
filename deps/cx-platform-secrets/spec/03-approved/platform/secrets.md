# `cx-platform/secrets` — the minimal keystore: one handle, one resolve seam, and custody that rises without moving anything

```cx
[module-meta name=secrets ring=1 tier=D status=current group=platform
  [standard ref='NIST SP 800-38D' title='Galois/Counter Mode (the AES-GCM a sealed provider encrypts under, through cx-stdlib/crypto and never re-implemented here)']]
```

**Status:** Current. Authored 2026-09-26 under **RULED: SEC-1**
([`ledger/rulings_2026_09_26_owner_decisions_designs_l26_l29.md`](../../../ledger/rulings_2026_09_26_owner_decisions_designs_l26_l29.md),
heading "SEC-1 — the minimal keystore that expands without impact"), the owner's acceptance of
Letter L28's option (a) on cx-private#1591. The decision was recorded before this document
existed. **Spec first:** the owner read this page before the one code branch SEC-1 orders, and
answered §9.2's six questions (SEC-1's 2026-09-26 note, Letters 30–32 (a)); that branch landed
the corpus and the bundled source in this repository, cx-home/cx-platform-secrets (Letter 31
(a)), and `status=new` flipped to `current` with them.

**Placement, stated before the spec rather than discovered after it (OL-15).** Ring 1, the
platform group (SEC-1 (2)): namespace `cx-platform/secrets`, this page, corpus
`conformance/platform/secrets.cxd` (the platform lane, `ring=2`), band `CXER7000–CXER7099`
([`governance.md`](../process/governance.md) §9.6). That placement is this module's row in
`registry/modules.cxd`, written before this page and `status=planned` until the code branch
lands its artifacts; `make placement-gate` holds the row to its ring and its directories.

Siblings: [`authz.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/authz.md),
whose one decision function every resolution passes through (§3.2);
[`audit.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md),
which carries the record every resolution writes (§3.3);
[`cxdm.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md) §12,
which owns the `secret` type the seam returns;
[`crypto.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/crypto.md)
§3.7, which owns the AES-GCM a sealed provider encrypts under;
[`security.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/core/security.md)
§2, which owns every capability the seam charges;
[`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md)
§3.4, whose rotation window a provider holds; and
[`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md)
§4.2, the first consumer (§5).

**How to read a normative sentence here.** §1–§5 and §8 are normative; every sentence in them is
one SEC-1 states. §6 lists the fixture rows the code branch writes, one per invariant and per
refusal. §7 and §9.1 are **(informative)**: §7 states the custody ladder SEC-1 names. §9.2 is
normative: it was the questions SEC-1 left to a decision, and each now carries the answer SEC-1's
2026-09-26 note gives (Letter 32 (a)) and the case that grades it (RS-38).

---

## §1. Scope — the six frozen invariants

`cx-platform/secrets` is the one place a credential's value is reached. Programs, feature
documents, deployment documents and audit records carry a **handle**; the value exists only
inside this module's resolve seam and the consuming module's effect point.

SEC-1 freezes six things **now, never moved**. Verbatim from the decision:

1. **The handle grammar** `handle:<provider>/<path>`.
2. **ONE resolve seam** in `cx-platform/secrets` (ring 1, platform group; registry row first),
   internal, impure, returning a `secret`-typed value alive for one operation at the effect
   point.
3. **The PEP** — every resolution is an `authz check` on `secrets:resolve <handle>` for the
   consumer module, the third call site of the one decision function.
4. **The audit record** `[secret-resolved handle= consumer= at=]`, never the value.
5. **The refusals** in the registered band CXER7000–7099: 7000 handle malformed, 7001 not granted,
   7002 provider unbound, 7003 value absent, 7004 a provider that would export a value, 7005 an
   `env` provider in a served profile.
6. **Rotation inside the provider** (`sso.md` §3.4's window), a handle resolving to the active
   value.

Handles, consumers, the PEP and the audit record never change when a later custody rung arrives;
a later rung is a provider row (§7).

---

## §2. The deployment row — `[secrets [provider …]]`

Providers are deployment rows, `[secrets [provider name= kind= …]]`, beside `[journal]` and
`[store]` in the deployment's `[runtime]` (the block is **(illustrative)**; its path and variable
name are examples):

```cx
[deployment name=crm-rest-sandbox
 [runtime
  [journal url='file://./var/sandbox/acts' stream=acts]
  [secrets
   [provider name=crm kind=sealed path='./var/sandbox/crm.sealed' key-from='env:CRM_SEALED_KEY']]
  [connectors
   [connector feature=crm-rest
     [gateway name=crm-api base-url='http://127.0.0.1:8801']
     [tenant name=tenant-north
       [credential gateway=crm-api handle='handle:crm/sandbox/north-client']]]]]]
```

A handle's `<provider>` is a provider row's `name=`; the handle
`handle:crm/sandbox/north-client` above resolves through the provider named `crm`, at the path
`sandbox/north-client`. A handle naming no provider row is `CXER7002`.

### §2.1. The three kinds

| `kind=` | Attributes | What it is | Where it may run |
|---|---|---|---|
| `sealed` | `path=<file>`, `key-from=env:<VAR>`, `key-from=file:<path>` or `key-from=keychain:<service>/<account>` (§9.2 (1)) | values encrypted under a master key only the client holds — AES-GCM through `cx-stdlib/crypto`; the vendor never holds the master key: client-exclusive custody by construction | every profile |
| `keychain` | `service=<service>` | the OS keychain — the custody ladder's first rung (§7): the handle `handle:<provider>/<path>` resolves the generic-password item whose service is the row's `service=` and whose account is `<path>`, read through `cx-stdlib/env`'s `keychain-read` (`env.md` §3.6: macOS Keychain, the Linux Secret Service). The value never leaves the operating system's store but to the seam; it is put there with the operating system's own tool, never by this module (`secrets-036`…`secrets-039`) | every profile |
| `env` | — | the value is read from the process environment, from the variable the handle's path names upper-cased with every character that is not a letter, a digit or `_` written `_` (`handle:os/home` reads `HOME`; `secrets-001`, `secrets-009`) | the development profile only; a served profile refuses it at boot, `CXER7005` |

**The sealed kind's cryptography is `crypto.md` §3.7's, never a second implementation.** A value
is sealed with `aead-encrypt` under an AES-GCM algorithm identifier (`aes-128-gcm`,
`aes-192-gcm` or `aes-256-gcm`, the identifier carrying the key length) and opened with
`aead-decrypt`. `aead-encrypt` generates the 12-byte nonce internally per call, so a nonce is
never chosen by this module, and `aead-decrypt` verifies the tag in constant time before it
returns any plaintext.

**No provider exports a value.** A provider row whose kind would hand a value to anything but the
resolve seam is refused, `CXER7004`. The three kinds of this release hand a value only to the seam.

### §2.2. Rotation lives in the provider

A handle resolves to the **active** value. The rotation window —
`[rotation active= next= overlap= not-after=]`, `sso.md` §3.4 — is held by the provider, and a
consumer never sees a window: the seam answers the active value, and `cx secrets rotate` (§4)
opens the window inside the provider.

---

## §3. The resolve seam

```
resolve(handle, consumer) → secret | err
```

**Internal.** The seam is never on `[?lib 'cx-platform/secrets']`'s public surface: no public
verb returns a value to a program. A consuming module calls it at its effect point, and the
returned value is `secret`-typed (`cxdm.md` §12) and alive for one operation.

**Impure.** Each kind charges the capabilities of what it reads, checked at the effect point
(`security.md` §2):

| Provider | Read | Capability |
|---|---|---|
| `kind=sealed` | the sealed file at `path=` | `read` on the path |
| `kind=sealed`, `key-from=env:<VAR>` | the master key from the environment variable `<VAR>` | `env` |
| `kind=sealed`, `key-from=file:<path>` | the master key from a client-held file, mode 0600 (§9.2 (1)) | `read` on the path |
| `kind=sealed`, `key-from=keychain:<service>/<account>` | the master key from the OS keychain item (§9.2 (1)) | `keychain` |
| `kind=keychain` | the value from the OS keychain item | `keychain` |
| `kind=env` | the value from the environment | `env` |

### §3.1. What a returned value is

The value is a `secret` (`cxdm.md` §12): it renders as `'‹redacted›'` at every output boundary —
every emit, every `[err]`, every log, every debug frame and every replay tape — and it compares
in constant time. It is alive for one operation at the effect point: a consumer resolves the
handle for the operation it is about to perform, and resolves again for the next one.

### §3.2. The PEP — the third call site of the one decision function

Every resolution is an `authz check` on `secrets:resolve <handle>` for the consumer module, made
through [`authz.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/authz.md)
§3.4's `check` — the single decision function, whose two call sites until now are the bus PEP
(every intent) and the store query PEP (every authorized planar read). The seam is the third call
site: it calls `check`, it never re-implements the decision, and a `[deny]` refuses `CXER7001`
with nothing resolved.

### §3.3. The audit record

Every resolution writes one record, `[secret-resolved handle= consumer= at=]` — the handle, the
consumer module and the instant, **never the value**.

---

## §4. The `cx secrets` verbs

The client's verb set is three verbs. **A value is never printed** — by any of them, on any
channel, the rule `connector.md` states as `CXER6311` for a resolved value.

| Verb | What it does |
|---|---|
| `cx secrets put` | stores a value under a handle |
| `cx secrets rotate` | sets a handle's `next` value and opens its rotation window inside the provider (§2.2; `sso.md` §3.4) |
| `cx secrets list` | lists the handles a provider holds — handles only |

---

## §5. The first consumer — `connector.md` §4.2 step 3

`connector.md` §4.2's chain is: the feature declares a scheme, the deployment binds a handle, and
at the effect point the handle is resolved and the scheme applied. Step 3's resolution is this
module's seam, and `connector.md` §4.2 carries one sentence citing this page. The binding's
handle is spelled `handle:` (`connector.md` §4.6's block, SEC-1 (1));
[`deployment-topology.md`](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/platform/deployment-topology.md)
§2.1's earlier `secret:` spelling retires.

---

## §6. Fixture rows — reserved for the code branch

One row per frozen invariant and per refusal. The ids are reserved here; the code branch writes
each case into `conformance/platform/secrets.cxd` and grades it.

| Id | Grades | The case |
|---|---|---|
| `secrets-001` | §1 (1) the handle grammar | `handle:crm/sandbox/north-client` resolves through the provider named `crm` at the path `sandbox/north-client` |
| `secrets-002` | §8 `CXER7000` | a handle not of the shape `handle:<provider>/<path>` refuses `CXER7000` |
| `secrets-003` | §1 (2) the seam | a resolution answers a `secret`-typed value, which emits as `'‹redacted›'` |
| `secrets-004` | §1 (2) internal | `[?lib 'cx-platform/secrets']` binds no verb that returns a value to a program |
| `secrets-005` | §1 (3) the PEP, permit | a consumer holding `secrets:resolve <handle>` resolves it, through `authz`'s `check` |
| `secrets-006` | §8 `CXER7001` | a consumer holding no `secrets:resolve <handle>` refuses `CXER7001` and nothing is resolved |
| `secrets-007` | §1 (4) the audit record | a resolution writes `[secret-resolved handle= consumer= at=]` and the record carries no value |
| `secrets-008` | §8 `CXER7002` | a handle whose provider no `[secrets [provider]]` row names refuses `CXER7002` |
| `secrets-009` | §8 `CXER7003` | a handle a bound provider holds no value for refuses `CXER7003` |
| `secrets-010` | §8 `CXER7004` | a provider row whose kind would export a value refuses `CXER7004` |
| `secrets-011` | §8 `CXER7005` | a `kind=env` provider in a served profile refuses `CXER7005` at boot |
| `secrets-012` | §1 (6) rotation | inside an open window a handle resolves to the active value, and after the deadline to the successor |
| `secrets-013` | §2.1 the sealed kind | a value put into a `kind=sealed` provider is stored AES-GCM-sealed and resolves under the client's master key |
| `secrets-014` | §4 the verbs | `cx secrets list` prints handles only, and no verb prints a value |
| `secrets-015` | §5 the first consumer | a connector gateway's `[credential handle=]` resolves through the seam at the effect point |

`secrets-016`…`secrets-035` grade §9.2's six answers, each named at its sentence there, and the
public surface's own examples.
---

## §7. The ladder (informative)

Every later rung of the custody ladder is a **provider row**; handles, consumers, the PEP and
the audit record never change. The rungs SEC-1 names, in order: the OS keychain (`kind=keychain`),
a cloud KMS holding the master key (`kind=kms`), tenant-scoped providers, and vault, HSM or split
custody with attestation (`kind=vault`). A client moves up the ladder by changing a provider
row; nothing a feature author or a consumer wrote moves with it.

**The first rung ships** (cx-platform-secrets#2): `kind=keychain` and a sealed provider's
`key-from=keychain:<service>/<account>` (§2.1, §3, §9.2 (1)), charged `keychain`
(`security.md` §2). The rest of the ladder stays §9.1's.

---

## §8. Error codes

Band `CXER7000–CXER7099`, registered in [`governance.md`](../process/governance.md) §9.6.

| Code | Name | When |
|---|---|---|
| `CXER7000` | `E_SECRETS_HANDLE_MALFORMED` | handle malformed — not of the shape `handle:<provider>/<path>` |
| `CXER7001` | `E_SECRETS_NOT_GRANTED` | not granted — the consumer's `authz check` on `secrets:resolve <handle>` answered `[deny]` |
| `CXER7002` | `E_SECRETS_PROVIDER_UNBOUND` | provider unbound — no `[secrets [provider]]` row names the handle's `<provider>` |
| `CXER7003` | `E_SECRETS_VALUE_ABSENT` | value absent — the bound provider holds no value at the handle's `<path>` |
| `CXER7004` | `E_SECRETS_PROVIDER_EXPORTS` | a provider that would export a value |
| `CXER7005` | `E_SECRETS_ENV_SERVED` | an `env` provider in a served profile |
| `CXER7006` | `E_SECRETS_PROVIDER_INVALID` | a provider row that cannot serve — no `name=` or a duplicate one, a sealed row with no `path=` or a `key-from=` that is not `env:<VAR>`, `file:<path>` or `keychain:<service>/<account>`, a keychain row with no `service=`, a master key that is unset, unreadable, absent from the keychain, not mode 0600 or not 32 bytes, or a store that is not a `[sealed-store v=1 alg=aes-256-gcm]` document (§9.2 (1), (6); `secrets-018`, `secrets-024`…`secrets-026`, `secrets-028`, `secrets-029`) |
| `CXER7007` | `E_SECRETS_VALUE_ESCAPES` | the one operation a resolved value was handed to answered the secret itself (§3; `secrets-035`) |

`CXER7008–CXER7099` are reserved. Reused, never re-coded: a keychain that cannot be asked is env's `CXER2505` (`env.md` §3.6), a capability denial is `CXER0271`, an
entry whose tag does not verify is crypto's `CXER3704` (`secrets-023`), an unbound audit sink at
boot is audit's `CXER6202` (`secrets-019`).

---

## §9. What is NOT in this release

### §9.1. Out of this release, each a later branch

- **The `kms` and `vault` kinds** — each a provider row on §7's ladder (the `keychain` kind,
  the first rung, ships: §2.1).
- **Tenant scoping** — a tenant-scoped provider is a rung of §7's ladder.
- **Secret-of-T** — `cxdm.md` §12.5 keeps `::secret` a standalone type; a `secret` composing with
  an underlying type needs a later grammar addition, and the seam returns the standalone type.

### §9.2. The six questions SEC-1 left, answered (normative)

These were the points this page had to leave unwritten. SEC-1's 2026-09-26 note (Letter 32 (a))
answers each; every sentence below carries the case that grades it (RS-38).

1. **The master key's source.** A `sealed` provider takes its master key from `key-from=env:<VAR>`
   (under `env`), `key-from=file:<path>` (under `read`) or `key-from=keychain:<service>/<account>`
   (under `keychain`, `security.md` §2 — the ladder's first rung, `env.md` §3.6's item), and a key
   file whose mode is not 0600 refuses `CXER7006` (`secrets-024`, `secrets-025`). A `key-from=`
   naming the keychain without both a service and an account refuses `CXER7006` at boot
   (`secrets-026`), and a keychain that holds no such item refuses `CXER7006` at the resolution
   that needs the key (`secrets-038`).
2. **The PEP request.** A resolution's request is `[authz-request [actor [module <namespace>]]
   [capability secrets:resolve] [slice <handle>]]`, `authz.md` §3.4's grammar: the consumer MODULE
   is the actor and the handle the slice, and the grants are the deployment's `[authz]` document,
   a grant's `[over]` covering every handle under it (`secrets-005`, `secrets-006`, `secrets-017`).
3. **The order and the record.** Provider rows validate at boot (`CXER7004`, `CXER7005`,
   `CXER7006`; `secrets-010`, `secrets-011`, `secrets-018`); at resolve the order is
   `CXER7000` → `CXER7002` → `CXER7001` → `CXER7003` (`secrets-016`), and every refused resolution
   writes the audit record, its detail carrying `refused=<code>` (`secrets-020`).
4. **The record's carrier.** `[secret-resolved …]` is the detail of an `audit.md` §2.1
   `[audit module=secrets action=:resolve]` record on the one audit stream, whose actor is the
   consumer module and whose subject is the handle (`secrets-007`, `secrets-019`).
5. **Served and development.** A deployment is served when its process listens — the XAP host,
   `[:serve]`, `cx flow serve` — and a one-shot `cx FILE`, `cx flow run` and `simulate` are
   development (`secrets-011`, `secrets-021`).
6. **The sealed file.** It is one CX document, `[sealed-store v=1 alg=aes-256-gcm [entry handle=
   slot=active|next nonce= ct= tag=]… [rotation handle= overlap= not-after=]…]`, each value sealed
   separately with the associated data the handle string followed by the slot, AES-256-GCM only
   (`secrets-013`, `secrets-022`, `secrets-023`, `secrets-028`, `secrets-029`); `cx secrets put
   <handle>` reads the value from stdin or `--from-env <VAR>`, never from an argument; `put` and
   `rotate` act on `sealed` only (`secrets-014`, `secrets-027`).

---

## §10. Integration map — every module this one touches, and what it owes each

| Module / spec | What this module uses | What it must NOT do |
|---|---|---|
| [`authz`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/authz.md) §3.4 | `check`, the one decision function, at every resolution (§3.2) | re-implement the decision; resolve before a `[permit]` |
| [`audit`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/audit.md) | the channel the `[secret-resolved]` record is written to (§3.3) | carry a value |
| [`crypto`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/stdlib/crypto.md) §3.7 | `aead-encrypt`, `aead-decrypt` under an AES-GCM identifier (§2.1) | choose a nonce; implement a cipher |
| [`cxdm.md`](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/cxdm.md) §12 | the `secret` type every resolution returns (§3.1) | return a value that is not `secret`-typed |
| [`security.md`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/core/security.md) §2 | `read` for the sealed file, `env` for an environment read (§3) | read anything without the capability that gates it |
| [`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §3.4 | the rotation window's record, held inside the provider (§2.2) | show a consumer a window |
| [`connector`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §4.2 | the first consumer: step 3's resolution is this seam (§5) | hand a value to a feature document, a gateway row or an audit record |
| the deployment's `[runtime]` ([`deployment-topology.md`](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/platform/deployment-topology.md)) | the `[secrets [provider]]` rows beside `[journal]` and `[store]` (§2) | carry a value in the deployment document |
