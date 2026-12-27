# Fleet cryptography audit: application crypto in XFX and Boss

2026-12-26, from the principal review (request 8cef4844): avoid duplicate cryptographic implementations; find a shared home instead of accumulating application-specific crypto.

## What the applications implement today

| Repository | File | Lines | Primitives | Existing evidence |
| --- | --- | --- | --- | --- |
| boss | `boss/p256.xsh` | 490 | NIST P-256 field and scalar arithmetic, point decode/encode, key generation, ECDH, ECDSA sign (RFC 6979 nonces, low-S) and verify | RFC 6979 / RFC 5903 vectors, ES256 verification in `tests/push.xsh` |
| boss | `boss/gcm.xsh` | 295 | AES-128-GCM, HKDF-SHA256 (extract/expand over `crypto.hmac_sha256`), RFC 8188 `aes128gcm` records | RFC 8291 §5 body, AES and HKDF vectors in `tests/push.xsh` |
| boss | `boss/push.xsh` | 249 | Web Push framing only: VAPID JWT fields (ES256 through `p256`), RFC 8291 key derivation and record sealing (through `gcm`) | loopback push endpoint tests |
| xfx | `src/subscription/rs256.xsh` | 355 | 30-bit-limb big integers, Montgomery modular exponentiation, SHA-256 PKCS#1 v1.5 RSA verification (RS256), JWKS parsing | `tests/subscription-auth.xsh` (vectors, bad `alg`/`kid`) |
| xsh | `src/modules/crypto.rs` | 128 (Rust) | Ed25519 verify, HMAC-SHA256 and its constant-time verify, PBKDF2-HMAC-SHA256, all over Graviola | XSH unit tests |

Boss's `tests/boundary.xsh` and the push tests keep the RFC vectors in place; XFX's subscription tests do the same. Nothing else in the fleet re-implements these primitives.

## What the fleet already has

- **Graviola** (`laputa-systems/graviola`, crate `graviola` 0.4.5, `Apache-2.0 OR ISC OR MIT-0`; Rust with formally verified s2n-bignum assembly for the field and scalar operations on aarch64 and x86_64) already implements, behind its public API:
  - `signing::ecdsa` — ECDSA P-256 and P-384 sign and verify; sign is RFC 6979 with the §3.6 extra randomness (`high/ecdsa.rs`), verify takes fixed-length `r || s`, `verify_asn1` takes DER;
  - `key_agreement::p256` (and `p384`, `x25519`, `mlkem768`) — ECDH with a static or one-shot private key;
  - `signing::rsa` — RSA verifying keys (2048 to 8192 bits) with `verify_pkcs1_sha256/384/512` and `verify_pss_sha256/384/512`, plus signing keys;
  - `aead::AesGcm` (and ChaCha20-Poly1305, XChaCha20-Poly1305);
  - `hashing` — SHA-256/384/512, SHA-3, HMAC-SHA256/384/512;
  - ASN.1 DER, PKCS#1, PKCS#8, SPKI parsing; Ed25519.
  - Not exposed: a public HKDF API. `rustls-graviola` builds TLS 1.13 HKDF from Graviola's HMAC through rustls's `HkdfUsingHmac`, and Graviola's ECDSA signer does not normalize `s` to low-S (the caller does that in one comparison).
- **XSH runtime** already links `laputa-graviola = "=0.4.5"` and `laputa-rustls-graviola = "=0.4.0"` and exposes a small `crypto` module over Graviola (`crypto.ed25519_verify`, `crypto.hmac_sha256`, `crypto.hmac_sha256_verify`, `crypto.pbkdf2_hmac_sha256`), plus `hash.sha256/sha512/...`. Boss already uses `crypto.hmac_sha256` for HKDF and `hash.sha256`; XFX's RS256 uses `hash.sha256`.
- **Smolith `h12tiny-tls-system`** is an operating-system trust store, PEM/pin policy and a `CryptoProvider` wrapper for rustls. It links Graviola and rustls-webpki but exports TLS trust and verifier policy only; it has no standalone P-256/ECDSA/HKDF/AES-GCM or RSA-verify API. Adding application primitives there would pull rustls into every consumer and is not a fit.
- `laputa-systems/signatures` is a RustCrypto mirror fork, not a fleet-owned library and not used by these programs.
- XD and xmcp do not implement cryptography of their own.

## Recommendation

**Make XSH's `crypto` module the shared home for application cryptography, implemented over the Graviola dependency XSH already carries.** This builds no new cryptographic library: Graviola owns the primitives, XSH's Rust runtime (`src/modules/crypto.rs` and its `graviola_cpu::require` feature gate) is the only layer that both XFX and Boss link at runtime, and both programs are XSH programs that cannot call a Rust crate directly.

Proposed surface (names indicative; the XSH captain owns the API and SPEC):

| Function | Graviola call |
| --- | --- |
| `crypto.p256_public(private)` | `signing::ecdsa::SigningKey::<P256>` public key (uncompressed point) |
| `crypto.p256_ecdsa_sign(private, message)` | `signing::ecdsa::SigningKey::<P256>::sign::<Sha256>` (fixed-length `r \|\| s`, RFC 6979) |
| `crypto.p256_ecdsa_verify(public, message, signature)` | `signing::ecdsa::VerifyingKey::<P256>::verify::<Sha256>` |
| `crypto.p256_ecdh(private, peer)` | `key_agreement::p256` |
| `crypto.aes128_gcm_seal(key, nonce, aad, plaintext)` / `crypto.aes128_gcm_open(...)` | `aead::AesGcm::encrypt` / `decrypt` (12-byte nonce, 16-byte tag) |
| `crypto.hkdf_sha256_extract(salt, ikm)` / `crypto.hkdf_sha256_expand(prk, info, length)` | RFC 5869 over `hashing::hmac` (the one composition Graviola does not expose; a few lines, no new primitives) |
| `crypto.rsa_verify_pkcs1_sha256(modulus, exponent, signature, message)` | `signing::rsa::VerifyingKey::verify_pkcs1_sha256` |

Then the applications shrink:

- **Boss** removes `boss/p256.xsh`, `boss/gcm.xsh` and their local HKDF/HMAC (about 785 lines) and keeps `boss/push.xsh` for Web Push framing only (VAPID JWT fields, RFC 8291 derivation, record sealing). Low-S normalization stays with the caller if VAPID needs it (Web Push verifiers accept high-S; the existing tests keep their vectors).
- **XFX** removes `src/subscription/rs256.xsh` (355 lines: 30-bit-limb big integers, Montgomery multiplication, SHA-256 PKCS#1) and calls `crypto.rsa_verify_pkcs1_sha256` from `src/subscription/auth.xsh`; JWKS parsing and claim checks stay in XSH. This also replaces the slow pure-XSH signing path the X6 tests spend seconds on.
- **Smolith `h12tiny-tls-system`** stays TLS-only; **Graviola** keeps owning the primitives; no new library or crate is created.

## Sequencing

- The XSH addition is a runtime capability (Graviola-backed `crypto` functions: `p256_*`, `aes128_gcm_*`, `hkdf_sha256_*`, `rsa_verify_pkcs1_sha256`) and shipped in XSH PR #1705. The migration followed: Boss `boss/p256.xsh` and `boss/gcm.xsh` now wrap `crypto.p256_public`/`p256_ecdsa_sign`/`p256_ecdsa_verify`/`p256_ecdh`, `crypto.aes128_gcm_seal`/`open` and `crypto.hkdf_sha256_extract`/`expand` and keep only DER encoding, low-S normalization and RFC 8291 framing; XFX `src/subscription/rs256.xsh` keeps JWKS parsing, key selection and the PKCS#1 RSA public-key DER build while verifying through `crypto.rsa_verify_pkcs1_sha256`. Both deleted their big-integer / block-cipher code.
- The common XSH pin was bumped to the release carrying #1705 (see [roadmap](roadmap.md)). The X4/X6 closing sets stay recorded at their frozen tree `1027a7a`; the new pin is qualified separately.
- No Boss architectural change was needed. The boundary work (approval and credential separation, `tests/boundary.xsh`; OS sandbox, `tests/sandbox.xsh`) is independent of this audit.
- The published vectors in `tests/push.xsh` (RFC 6979, RFC 5903, NIST GCM, RFC 8291) and `tests/subscription-auth.xsh` stay as the regression suite over the wrappers.
