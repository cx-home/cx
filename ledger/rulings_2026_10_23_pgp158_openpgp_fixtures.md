# Ruling 2026-10-23: cx-stdlib/openpgp's fixtures — gnupg in the devbox, RFC 9580's text (PGP158-1, PGP158-2)

**Status: RULED (the owner, via the integrator on STREAMS/state/claims.txt, RULINGS PGP158-1 of 2026-10-23T03:32:38Z and PGP158-2 of 2026-10-23T04:49:24Z; recorded by core-data-epic).** cx-core-code#158 (OpenPGP, the design of record: the integration record design in cx-home/cx-decisions, branch design/g3-migration, §11; 1989-g3, 1989-q4a) needed an independent interop fixture and the RFC's own test vectors.

> RULING owner 2026-10-23T03:32:38Z (via integrator): PGP158-1 = (a) gnupg joins the devbox (cx-core-code's devbox.json) so cx-core-code#158's independent RFC 4880 v4 interop fixture is generated there.

> RULING owner 2026-10-23T04:49:24Z (via integrator): PGP158-2 = (a) core-data-epic fetches rfc9580.txt (RFC 9580 Appendix A vectors, rfc-editor.org) into cx-core-code#158's fixture directory, verbatim, with its source URL and sha256 recorded beside it; gnupg joins cx-private's devbox.json under PGP158-1

## The decisions

- **PGP158-1 = (a).** gnupg is a devbox package (cx-private's `devbox.json`; cx-core-code has no devbox of its own). The v4 interop fixture (`fixtures/openpgp/gnupg/` in cx-core-code) is made once with it — keys, messages and signatures gnupg wrote, the module's own output gnupg read back — and committed; no target regenerates it.
- **PGP158-2 = (a).** `fixtures/openpgp/rfc9580.txt` is RFC 9580 verbatim, its URL, fetch time and sha256 in `rfc9580.txt.source`; the tests read Appendix A from the file and check the sha256.

Where it lands: the cx-private pins of cx-core-code that carry `stdlib/openpgp.cx`, and the devbox merge (integrator/gnupg).

Cites: cx-core-code#158; cx-private#1989.
