# storefront

A XAP scaffolded by `cx xap init`. Three authored layers, and they compose
as generated — nothing to fix before it runs.

| File | Layer |
|---|---|
| `thing.feature.cxd` | base feature |
| `owner.feature.cxd` | base feature — registers the same key |
| `thing-of-owner.feature.cxd` | **composite** — joins them, derives a noun neither has |
| `storefront.xap.cxd` | wiring: features enabled, principals, the agent's dial |
| `storefront.surface.cxd` | materialization: verbs bound to media |

```bash
cx --allow-read compose.cx
```

## Three things the skeleton is trying to show you

**A composite is a feature nobody authored the data for.** `owned-thing`
is in neither base — a relationship between two features can only live
above both.

**Features stay independent, and the gate enforces it.** The rule "a thing
can only be created for an owner that was registered" is on the
*composite*, not on `thing`. Move it into `thing.feature.cxd` and compose
again: W4 refuses it, because a base naming another feature's verb would
mean `thing` could never be enabled alone.

**Ambiguity is a value, not a guess.** Both bases define a bare `list`.
With both enabled, `[do list]` returns a value listing both candidates. A
client turns that into a prompt; it may not auto-pick. The same pair shows
that enabling a feature never silently changes what an existing utterance
meant.

## Next

- Rename the nouns and verbs to your domain; the shapes carry over.
- Add a component per feature (`bind`, `emits`, and a view) to run the
  cascade — PEP → journal → ordered bus, with state as the fold.
- A client is a SEPARATE project (`cx xap init storefront --client` scaffolds
  a RUNNABLE one — generic tables derived from the surface's `shows`, a
  floor for your own views): a XAP never embeds its renderer.

## Before your first client asks for a custom verb

Read **docs/llm/model-customization.md** (published at
https://cxhome.org/llm/model-customization.md). It answers the question that
decides your architecture: what one tenant may change, what must change for
everyone, and why.

The short version, so you know whether you need it yet: a tenant customizes
its SURFACE (arrangement, presentation, look and feel — journaled commands,
replayed onto each new base) and its CONTRACT (rename / add / tighten /
select, in an `[instance …]` binding). A tenant never customizes BEHAVIOUR.
That is deliberate, not a gap: one code path per feature means one release
reaches every tenant, and the toolchain can tell you which tenants a change
breaks before you ship it. When a client genuinely needs new behaviour, you
author a new feature and compose it BESIDE the shared one — the two bases
here, `thing` and `owner`, are that shape already, and the compose gate
checks the seam between them.

Run the model on this very scaffold: `conformance/xap/xap-compose.cxd`
cases `xap-compose-128` through `-132` instantiate the `thing` feature above
for two different tenants, ship a v2, re-bless one tenant onto it, and show
the refinement that was legal against v1 refusing against v2.
