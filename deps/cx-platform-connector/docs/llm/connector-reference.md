# `cx-platform/connector`

The connector engine every connector feature runs on: the capability check at
the effect point, the open handle registry, the token cache, the spend ledger
and handle resolution.

A pure-CX package (RULED: RS-25) — no V code of its own. Source:
[`stdlib/connector.cx`](https://github.com/cx-home/cx-platform-connector/blob/main/stdlib/connector.cx).
Corpus:
[`conformance/platform/connector.cxd`](https://github.com/cx-home/cx-platform-connector/blob/main/conformance/platform/connector.cxd).
Spec:
[`spec/03-approved/platform/connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md).

**The audit sink** (connector.md §4.4). Every outbound call writes one
`audit` record to the sink the deployment binds; the record's durability is
the sink journal's, and the deployment chooses it. A sink that carries audit
records alone is opened with its records flushed in groups (RULED:
AUDIT-FLUSH (a)):

```cx
[?let [= $j [$journal:open 'file:///var/acme/audit' 'tenant-17' {durability: 'background', flush-interval-ms: '10'}]]
      [= $b [$audit:bind $j {stream: 'cx:audit'}]]
  …]
```

A process crash loses no acknowledged record; a power loss loses at most the
last interval of **audit** records, never a payload, a watermark or a commit.
The store default stays `full` (one device flush a record); a journal that also
carries data keeps it.
