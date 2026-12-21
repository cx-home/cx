# OpenPGP fixtures for `[transport encryption=:openpgp]`

These fixtures grade `connector.md` §3.13.10 and §3.14.10 (cx-core-code#158). gnupg made them on 2026-10-23, under the owner's PGP158-1 (a). `gpg-version.txt` records the gnupg version. No make target regenerates them.

## Keys

The keys are the test keys of cx-core-code's `fixtures/openpgp/gnupg/`, copied byte for byte. That README records how they were generated.

| File | Key | Role in the live case |
|---|---|---|
| `ed.sec.asc` | Ed Test: an Ed25519 primary key with a cv25519 subkey, no passphrase | this side's secret key, bound to `key-handle=` |
| `ed.pub.asc` | the same key, public | used by the case to check this side's signature on a `put` |
| `rsa.pub.asc` | RSA Test: RSA-3072, public | the partner's public key, bound to `verify-with=` |
| `rsa.sec.asc` | the same key, secret | used by the case to decrypt what a `put` sent, standing in for the partner |

## Files

```
printf 'id,qty\n7,3\n8,5\n' > orders-7.csv
gpg --batch --pinentry-mode loopback --passphrase '' -r ed@example.org -u rsa@example.org -o orders-7.csv.gpg -es orders-7.csv
gpg --batch -r ed@example.org -o orders-8-unsigned.csv.gpg -e orders-7.csv
gpg --batch --pinentry-mode loopback --passphrase '' -r ed@example.org -u ed@example.org -o orders-9-wrong-signer.csv.gpg -es orders-7.csv
```

- `orders-7.csv.gpg` is the partner's file: encrypted to Ed and signed by RSA. Through the gateway, a `get` answers the plaintext `orders-7.csv` and the RSA fingerprint as the signer.
- `orders-8-unsigned.csv.gpg` is encrypted to Ed and not signed. A `get` refuses it with CXER6328.
- `orders-9-wrong-signer.csv.gpg` is encrypted to Ed and signed by Ed, a key outside the partner's ring. A `get` refuses it with CXER7706.
- The live case also flips one octet of `orders-7.csv.gpg` in memory. A `get` of that file refuses with CXER7703.
- `ack-7-cx-made.csv.asc` is what a `put` of `ack,7\nack,8\n` sent through the gateway: signed with Ed and encrypted to RSA. `transcript.txt` records gnupg decrypting it and reporting a good Ed signature. The signature time is cut from the transcript.
