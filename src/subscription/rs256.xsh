##! Pure XSH RS256 verification for JWKS-published ID-token keys.

use bytes
use hash
use json

const LIMB_BITS = 30
const LIMB_BASE = 1073741824
const LIMB_MASK = 1073741823
const SHA256_DIGEST_INFO = [48, 49, 48, 13, 6, 9, 96, 134, 72, 1, 101, 3, 4, 2, 1, 5, 0, 4, 32]
const MIN_MODULUS_BYTES = 256
const MAX_MODULUS_BYTES = 512
const ALLOWED_ALGORITHMS = ["RS256"]

## One RSA public key from a JWKS document.
export type RsaKey = {kid: Str?, n: List[Int], e: Int, bytes: Int}

## One parsed JSON Web Key Set.
export type KeySet = {keys: List[RsaKey]}

type ParsedJws = {alg: Str, kid: Str?, signing_input: Bytes, signature: Bytes, payload: Bytes}

proc text_or(value: Any) -> Str? {
  if let Ok(found) = value.require(Str) { found } else { null }
}

proc digit_value(code: Int) -> Int {
  return code when code >= 0 and code <= 9
  return code + 48 - 55 when code >= 17 and code <= 22
  return code + 48 - 87 when code >= 49 and code <= 54
  -1
}

proc base64url_bytes(text: Str) -> Result[Bytes, Error] {
  var standard = text.replace("-", with: "+").replace("_", with: "/")
  while standard.count_chars() % 4 != 0 { standard += "=" }
  standard.base64_decode()
}

proc limbs_from_be(data: Bytes) -> List[Int] {
  var limbs = []
  var index = 0
  while index < data.len() {
    var carry = data.byte_at(index) ?? 0
    var j = 0
    while j < limbs.len() {
      let value = limbs[j] * 256 + carry
      limbs[j] = value.bit_and(LIMB_MASK)
      carry = value.word_shr(LIMB_BITS)
      j += 1
    }
    while carry > 0 {
      limbs += [carry.bit_and(LIMB_MASK)]
      carry = carry.word_shr(LIMB_BITS)
    }
    index += 1
  }
  while !limbs.is_empty() and limbs[-1] == 0 { limbs = limbs[0..limbs.len() - 1] }
  limbs
}

proc limbs_to_be(limbs: List[Int], length: Int) -> Bytes {
  var work = limbs[0..limbs.len()]
  if work.is_empty() { work = [0] }
  var out = [0]
  var k = 1
  while k < length { out += [0]; k += 1 }
  var pos = length - 1
  while pos >= 0 {
    var rem = 0
    var j = work.len() - 1
    while j >= 0 {
      let cur = rem * LIMB_BASE + work[j]
      work[j] = cur.word_shr(8)
      rem = cur.bit_and(255)
      j -= 1
    }
    while !work.is_empty() and work[-1] == 0 { work = work[0..work.len() - 1] }
    out[pos] = rem
    pos -= 1
  }
  bytes.from_ints(out)?
}

proc cmp_limbs(a: List[Int], b: List[Int]) -> Int {
  return -1 when a.len() < b.len()
  return 1 when a.len() > b.len()
  var i = a.len() - 1
  while i >= 0 {
    return 1 when a[i] > b[i]
    return -1 when a[i] < b[i]
    i -= 1
  }
  0
}

proc sub_limbs(a: List[Int], b: List[Int]) -> List[Int] {
  var out = [0]
  var k = 1
  while k < a.len() { out += [0]; k += 1 }
  var borrow = 0
  var i = 0
  while i < a.len() {
    let other = if i < b.len() { b[i] } else { 0 }
    var diff = a[i] - other - borrow
    if diff < 0 {
      diff += LIMB_BASE
      borrow = 1
    } else {
      borrow = 0
    }
    out[i] = diff
    i += 1
  }
  while !out.is_empty() and out[-1] == 0 { out = out[0..out.len() - 1] }
  out
}

proc double_mod(x: List[Int], n: List[Int]) -> List[Int] {
  var out = [0]
  var k = 1
  while k < x.len() { out += [0]; k += 1 }
  var carry = 0
  var i = 0
  while i < x.len() {
    let value = x[i] * 2 + carry
    out[i] = value.bit_and(LIMB_MASK)
    carry = value.word_shr(LIMB_BITS)
    i += 1
  }
  if carry != 0 { out += [carry] }
  if cmp_limbs(out, n) >= 0 { out = sub_limbs(out, n) }
  out
}

proc mont_inverse(n0: Int) -> Int {
  var inv = 1
  var step = 0
  while step < 5 {
    let product = n0 * inv % LIMB_BASE
    let factor = if product <= 2 { 2 - product } else { LIMB_BASE + 2 - product }
    inv = inv * factor % LIMB_BASE
    step += 1
  }
  (LIMB_BASE - inv) % LIMB_BASE
}

proc mont_mul(a: List[Int], b: List[Int], n: List[Int], n0_inv: Int) -> List[Int] {
  let l = n.len()
  var ap = [0]
  var k = 1
  while k < l { ap += [0]; k += 1 }
  var bp = [0]
  k = 1
  while k < l { bp += [0]; k += 1 }
  var ai = 0
  while ai < a.len() and ai < l {
    ap[ai] = a[ai]
    ai += 1
  }
  var bi_index = 0
  while bi_index < b.len() and bi_index < l {
    bp[bi_index] = b[bi_index]
    bi_index += 1
  }
  var t = [0]
  k = 1
  while k < l + 2 { t += [0]; k += 1 }
  var i = 0
  while i < l {
    let bi = bp[i]
    var carry = 0
    var j = 0
    while j < l {
      let sum = t[j] + ap[j] * bi + carry
      t[j] = sum.bit_and(LIMB_MASK)
      carry = sum.word_shr(LIMB_BITS)
      j += 1
    }
    let top = t[l] + carry
    t[l] = top.bit_and(LIMB_MASK)
    t[l + 1] = t[l + 1] + top.word_shr(LIMB_BITS)
    let mm = (t[0] * n0_inv).bit_and(LIMB_MASK)
    let first = t[0] + mm * n[0]
    carry = first.word_shr(LIMB_BITS)
    j = 1
    while j < l {
      let sum = t[j] + mm * n[j] + carry
      t[j - 1] = sum.bit_and(LIMB_MASK)
      carry = sum.word_shr(LIMB_BITS)
      j += 1
    }
    let mid = t[l] + carry
    t[l - 1] = mid.bit_and(LIMB_MASK)
    t[l] = t[l + 1] + mid.word_shr(LIMB_BITS)
    t[l + 1] = 0
    i += 1
  }
  var out = t[0..l]
  if t[l] != 0 or cmp_limbs(out, n) >= 0 {
    let widened = [@out, t[l]]
    out = sub_limbs(widened, n)
  }
  while !out.is_empty() and out[-1] == 0 { out = out[0..out.len() - 1] }
  out
}

proc modulus_square_r(n: List[Int]) -> List[Int] {
  var x = [1]
  if cmp_limbs(x, n) >= 0 { x = sub_limbs(x, n) }
  let rounds = n.len() * LIMB_BITS * 2
  var i = 0
  while i < rounds {
    x = double_mod(x, n)
    i += 1
  }
  x
}

proc rsa_verify_raw(signature: Bytes, n: List[Int], exponent: Int, expected_bytes: Int) -> Result[Bytes, Error] {
  fail "signature length mismatch" unless signature.len() == expected_bytes
  let s = limbs_from_be(signature)
  fail "signature out of range" when cmp_limbs(s, n) >= 0
  let n0_inv = mont_inverse(n[0])
  let r2 = modulus_square_r(n)
  let base = mont_mul(s, r2, n, n0_inv)
  let one_mont = mont_mul([1], r2, n, n0_inv)
  var mask = 1
  while mask * 2 <= exponent { mask = mask * 2 }
  var acc = one_mont
  var started = false
  while mask >= 1 {
    let set = exponent / mask % 2 != 0
    if started or set {
      acc = mont_mul(acc, acc, n, n0_inv)
      if set { acc = mont_mul(acc, base, n, n0_inv) }
      started = true
    }
    mask = mask / 2
  }
  let plain = mont_mul(acc, [1], n, n0_inv)
  Ok(limbs_to_be(plain, expected_bytes))
}

proc pkcs1_sha256_digest(message: Bytes) -> Bytes {
  let digest_hex = hash.sha256(message).hex()
  let raw = collect {
    var i = 0
    while i < 64 {
      let high = digit_value((digest_hex.byte_at(i) ?? -1) - 48)
      let low = digit_value((digest_hex.byte_at(i + 1) ?? -1) - 48)
      yield high * 16 + low when high >= 0 and low >= 0
      i += 2
    }
  }
  bytes.from_ints(raw)?
}

proc verify_pkcs1_sha256(encoded: Bytes, message: Bytes) {
  let k = encoded.len()
  fail "encoded message too short" unless k >= SHA256_DIGEST_INFO.len() + 11
  fail "invalid PKCS1 block type" unless (encoded.byte_at(0) ?? 0) == 0 and (encoded.byte_at(1) ?? 0) == 1
  var i = 2
  while i < k and (encoded.byte_at(i) ?? 0) == 255 { i += 1 }
  fail "PKCS1 padding too short" unless i - 2 >= 8
  fail "PKCS1 separator missing" unless (encoded.byte_at(i) ?? 0) == 0
  i += 1
  let tail = encoded.slice(i)
  let digest = pkcs1_sha256_digest(message)?
  fail "PKCS1 DigestInfo prefix mismatch" unless tail.len() == SHA256_DIGEST_INFO.len() + digest.len()
  var j = 0
  while j < SHA256_DIGEST_INFO.len() {
    fail "PKCS1 DigestInfo prefix mismatch" unless (tail.byte_at(j) ?? -1) == SHA256_DIGEST_INFO[j]
    j += 1
  }
  fail "PKCS1 digest mismatch" unless tail.slice(SHA256_DIGEST_INFO.len()) == digest
  Ok(())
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
    let e_limbs = limbs_from_be(e_bytes)
    fail "JWKS exponent too large" when e_limbs.len() > 2
    var exponent = 0
    var e_index = 0
    while e_index < e_limbs.len() {
      exponent += e_limbs[e_index] * (if e_index == 0 { 1 } else { LIMB_BASE })
      e_index += 1
    }
    fail "JWKS exponent must be odd and at least 3" unless exponent >= 3 and exponent % 2 == 1
    let n_limbs = limbs_from_be(n_bytes)
    fail "JWKS modulus must be odd" unless !n_limbs.is_empty() and n_limbs[0] % 2 == 1
    var kid = null
    if let Ok(found) = (fields.get("kid") ?? null).require(Str) { kid = found }
    yield RsaKey(kid:, n: n_limbs, e: exponent, bytes: n_bytes.len())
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
  let encoded = rsa_verify_raw(parsed.signature, key.n, key.e, key.bytes)?
  verify_pkcs1_sha256(encoded, parsed.signing_input)
  Ok(parsed.payload)
}
