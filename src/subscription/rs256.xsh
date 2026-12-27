##! RS256 verification for JWKS-published ID-token keys over the XSH crypto wrapper (Graviola).

use bytes
use crypto
use json

const MIN_MODULUS_BYTES = 256
const MAX_MODULUS_BYTES = 512
const ALLOWED_ALGORITHMS = ["RS256"]

## One RSA public key from a JWKS document: its optional key id and the PKCS#1 DER RSAPublicKey.
export type RsaKey = {kid: Str?, public_key: Bytes}

## One parsed JSON Web Key Set.
export type KeySet = {keys: List[RsaKey]}

type ParsedJws = {alg: Str, kid: Str?, signing_input: Bytes, signature: Bytes, payload: Bytes}

proc text_or(value: Any) -> Str? {
  if let Ok(found) = value.require(Str) { found } else { null }
}

proc base64url_bytes(text: Str) -> Result[Bytes, Error] {
  var standard = text.replace("-", with: "+").replace("_", with: "/")
  while standard.count_chars() % 4 != 0 { standard += "=" }
  standard.base64_decode()
}

pure der_length(length: Int) -> Bytes {
  if length < 128 { return bytes.from_ints([length]) ?? b"" }
  if length < 256 { return bytes.from_ints([129, length]) ?? b"" }
  bytes.from_ints([130, length / 256, length % 256]) ?? b""
}

# ASN.1 DER INTEGER of an unsigned big-endian value.
pure der_integer(value: Bytes) -> Bytes {
  var start = 0
  while start < value.len() - 1 and (value.byte_at(start) ?? 0) == 0 { start += 1 }
  let trimmed = value[start..]
  let sign = if (trimmed.byte_at(0) ?? 0) >= 128 { bytes.from_ints([0]) ?? b"" } else { b"" }
  let body = bytes.concat([sign, trimmed])
  bytes.concat([bytes.from_ints([2]) ?? b"", der_length(body.len()), body])
}

# PKCS#1 RSAPublicKey: SEQUENCE { modulus INTEGER, publicExponent INTEGER }.
pure pkcs1_public_key(modulus: Bytes, exponent: Bytes) -> Bytes {
  let content = bytes.concat([der_integer(modulus), der_integer(exponent)])
  bytes.concat([bytes.from_ints([48]) ?? b"", der_length(content.len()), content])
}

## Parse a JWKS document into RSA signing keys (kty RSA, use sig or absent, alg RS256 or absent).
export proc parse_jwks(document: Any) -> Result[KeySet, Error] {
  let root = document.require(Map[Any])?
  let raw_keys = root.get("keys")?.require(List[Any])?
  fail "JWKS has too many keys" when raw_keys.len() > 64
  let keys = collect {
    for entry in raw_keys {
      let fields = entry.require(Map[Any])?
      let kty = fields.get("kty")?.require(Str) ?? ""
      continue unless kty == "RSA"
      let use_value = text_or(fields.get("use") ?? null) ?? "sig"
      continue unless use_value == "sig" or use_value == ""
      let alg = text_or(fields.get("alg") ?? null) ?? "RS256"
      continue unless alg == "RS256"
      let n_text = text_or(fields.get("n") ?? null) ?? ""
      let e_text = text_or(fields.get("e") ?? null) ?? ""
      fail "JWKS RSA key missing modulus" if n_text.is_empty() or e_text.is_empty()
      let n_bytes = base64url_bytes(n_text)?
      let e_bytes = base64url_bytes(e_text)?
      fail "JWKS modulus too small" when n_bytes.len() < MIN_MODULUS_BYTES
      fail "JWKS modulus too large" when n_bytes.len() > MAX_MODULUS_BYTES
      fail "JWKS exponent too large" when e_bytes.len() > 4
      let last = e_bytes.byte_at(e_bytes.len() - 1) ?? 0
      fail "JWKS exponent must be odd and at least 3" unless last % 2 == 1 and (e_bytes.len() > 1 or last >= 3)
      fail "JWKS modulus must be odd" unless (n_bytes.byte_at(n_bytes.len() - 1) ?? 0) % 2 == 1
      var kid = null
      if let Ok(found) = (fields.get("kid") ?? null).require(Str) { kid = found }
      yield RsaKey(kid:, public_key: pkcs1_public_key(n_bytes, e_bytes))
    }
  }
  Ok(KeySet(keys))
}

proc split_jws(token: Str) -> Result[ParsedJws, Error] {
  let parts = token.split(separator: ".")
  fail "JWT does not have three parts" unless parts.len() == 3
  let header_bytes = base64url_bytes(parts[0])?
  let header = json.decode(header_bytes.utf8() ?? { |_| fail "JWT header is not UTF-8" })?.require(Map[Any])?
  let alg = text_or(header.get("alg") ?? null) ?? ""
  fail f"unsupported JWT algorithm: {alg}" unless alg in ALLOWED_ALGORITHMS
  var kid = null
  if let Ok(found) = (header.get("kid") ?? null).require(Str) { kid = found }
  let payload = base64url_bytes(parts[1])?
  let signature = base64url_bytes(parts[2])?
  fail "empty JWT signature" if signature.is_empty()
  Ok(ParsedJws(alg:, kid:, signing_input: bytes.from_text(parts[0] + "." + parts[1]), signature:, payload:))
}

proc select_key(set: KeySet, kid: Str?) -> Result[RsaKey, Error] {
  if let wanted = kid {
    let matches = [key for key in set.keys if key.kid != null and key.kid == wanted]
    fail f"no JWKS key for kid {wanted}" if matches.is_empty()
    fail f"ambiguous JWKS key id {wanted}" when matches.len() > 1
    return Ok(matches[0])
  }
  fail "JWT key id missing for multi-key JWKS" when set.keys.len() != 1
  fail "JWKS has no RSA signing key" when set.keys.is_empty()
  Ok(set.keys[0])
}

## Verify an RS256 JWS compact token against a JWKS key set; returns the decoded payload bytes.
export proc verify(token: Str, set: KeySet) -> Result[Bytes, Error] {
  let parsed = split_jws(token)?
  let key = select_key(set, parsed.kid)?
  fail "RS256 signature does not verify" unless crypto.rsa_verify_pkcs1_sha256(key.public_key, parsed.signing_input, parsed.signature)?
  Ok(parsed.payload)
}
