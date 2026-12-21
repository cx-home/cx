# The mock identity provider's SAML material

Three files that are what a service provider actually receives, and one
that is what an identity provider needs in order to send them:

- `idp-response.xml` — a signed `<samlp:Response>`, single line, exactly as
  an identity provider POSTs it. The **Assertion** is signed (enveloped
  signature, exclusive C14N, RSA-SHA256), which is what most identity
  providers do.
- `idp-assertion.xml` — the same `<saml:Assertion>` on its own, byte for
  byte as it appears inside the response. It is the PLAINTEXT the in-tree
  identity provider encrypts for `/saml/response-encrypted`
  (`scripts/sso_interop/idp.cx`, #1400): a tenant whose security policy
  forbids plaintext assertions sends exactly this, wrapped in an
  `<saml:EncryptedAssertion>`. It declares its own `xmlns:saml`, so it
  canonicalizes identically whether it is read standalone or spliced back
  into the response — which is why the signature still verifies after
  decryption.
- `idp-jwks.json` — the **public** half of the signing key, as a JWKS.

## The fixture's private half is deliberately not here

Verifying needs only the public key, so only the public key of
`idp-response.xml` is committed. That keeps a credential-shaped file out of
the tree, and it means those two files are exactly the material a real
service provider is configured with — nothing more.

The consequence is that this response cannot be re-signed from what is here.
That is the right trade: the response is a fixed test vector, and nothing
should be minting new assertions from it.

## `idp-live-key.json` — the MINTING key, and why this one's private half is

A fourth file, and the only one that carries private material:

- `idp-live-key.json` — an RSA-2048 pair and a P-256 pair, each with a
  self-signed certificate, for the in-tree identity provider's
  **live-minting** routes (`scripts/sso_interop/idp.cx`, `/saml/sso` and
  `/saml/metadata`, RULED: 1394-b).

The difference between this key and the fixture's is what each is **for**.
The fixture is a recording: a document signed once, pinned, and read back
with a `now` the reader has to be told — so only its public half is
material, and a private half would be a credential-shaped file with no job.
This one has to **mint**: the interop step asks it for an assertion dated
seconds ago, addressed to the service provider, answering the request the
relying party just sent, so that the SAML **accept** path is graded over a
socket instead of against a recording (sso.md §9.4). A minting key that is
not in the tree is a step nobody can run.

It authenticates nothing, it is not derived from any deployment, it was
generated for this file alone, and the only hosts it names are the reserved
example ones. Both certificates carry fixed serials and fixed dates, so they
regenerate byte-for-byte:

```sh
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out idplive.pem
openssl req -x509 -key idplive.pem -subj /CN=idp.example -sha256 \
  -set_serial 0x49445031 -not_before 20260912000000Z -not_after 20360909000000Z
openssl ecparam -name prime256v1 -genkey -noout -out idplive-ec.pem
openssl req -x509 -key idplive-ec.pem -subj /CN=idp-ec.example -sha256 \
  -set_serial 0x49445032 -not_before 20260912000000Z -not_after 20360909000000Z
```

The key pairs themselves are drawn from OS entropy and are therefore NOT
reproducible — regenerating them produces a different, equally valid pair,
and nothing pins their octets.

## Regenerating it, if the assertion ever has to change

The recipe is the one the signature specification prescribes, and every step
is a standard tool — no repository code is in the loop, so this material is
an independent input rather than a recording of our own output:

```sh
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out idp.pem

# 1. the assertion WITHOUT any Signature, single line, self-contained
#    (it declares its own xmlns:saml so the fragment and the in-context
#    exclusive form canonicalize identically)
xmllint --exc-c14n assertion-nosig.xml > assertion.c14n

# 2. DigestValue = base64(sha256(those octets))
openssl dgst -sha256 -binary assertion.c14n | base64

# 3. SignedInfo carrying that DigestValue, canonicalized the same way
xmllint --exc-c14n signedinfo.xml > signedinfo.c14n

# 4. SignatureValue = base64(RSA-SHA256(SignedInfo octets))
openssl dgst -sha256 -sign idp.pem signedinfo.c14n | base64

# 5. insert <ds:Signature> into the Assertion after <saml:Issuer>, wrap the
#    Assertion in the Response, and publish the public half as a JWKS
openssl rsa -in idp.pem -noout -modulus     # n, hex -> base64url
```

Two things that are easy to get wrong and cost an afternoon:

- **Exclusive C14N reorders attributes** (`IssueInstant` before `Version`),
  so the canonical octets are not the bytes you typed. Digest the
  canonicalizer's output, never the source.
- **The enveloped-signature transform digests the assertion with the
  Signature removed**, so step 1's input carries no Signature at all — and
  that is why the Signature's position inside the Assertion does not change
  the digest.

## What this material is not

It is a test vector generated for these examples and used nowhere else. It
authenticates nothing, it is not derived from any real deployment, and the
issuer and audience it names (`https://idp.example`, `https://rp.example`)
are reserved example hosts.
