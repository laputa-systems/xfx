use bytes
use fs
use json
use net
use process
use subscription.auth
use subscription.rs256
use time

const TEST_JWKS = """{"keys":[{"kty":"RSA","kid":"test-key-1","use":"sig","alg":"RS256","n":"mBRMVIv7l_fPLPIldVDl82i-dYCv3xn2l4TDbztBiMWwbJAwH4XnYxOhqDCCSr0DPFcYrPw1qRp0_IMGBENTVqHGTYZSF0OA1mRvN0aORxDAnlKsKt-4-XOgWy_RBFv1eJgc_XSlIOH8YNfQmtY0bsegF5d03AA0ID_Kn7RIVXL1rbqYw1AYBjiYqi7HUsorAsd8F9iR5riJdMwXsmDhBOSDC-Zfh7yR7oduXp-zcLTgmuvsWqT8jY2CZ4OOqyOZ71TcisdC1vnVRrh7cRlMDEntjOFfc-0rz_Y8BsKuz-DnH0zWx3Age2H7Mk9B8dw1rzJToRiHtJOTY99-Y-H8uQ","e":"AQAB"}]}"""
const OTHER_JWKS = """{"keys":[{"kty":"RSA","kid":"test-key-1","use":"sig","alg":"RS256","n":"vBF9UgK0KgrKI8tRN8gLwVohXPC0AFublGwYNGpO-up_SOjddJnZVokpHJ1GKXCTgkdarnNZ0O6i7fBAdlnTMyuY1K1sKsRwbg5cav2ljQFkRqCR9WZTrlVoz_Zg8SuWq76e3tPeoXkxBwIFogsAlgUdBue2xlakWoX2m1VSDnKJTNddDkftPg-xahFXCMPwXaUpUHI7mhmDoSOUEm_fKsDbl_lQ7u3pr9oyCQ-uPAhssOJFWnO_tNmjC1NsEtnWZ5jqBMZx5chaL5Yj04cgFvbT8wMaOYrFMuj2r6x-qgob7tBdOfDI1b9LQ-VpXTDL6zPpERGVWMlkbnLwm683ww","e":"AQAB"}]}"""
const GOOD_TOKEN = "eyJhbGciOiJSUzI1NiIsImtpZCI6InRlc3Qta2V5LTEiLCJ0eXAiOiJKV1QifQ.eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbSIsImF1ZCI6Im9haWFwcF90ZXN0Iiwic3ViIjoic3ViamVjdC0xIiwiZW1haWwiOiJmaXh0dXJlQGV4YW1wbGUuaW52YWxpZCIsImV4cCI6NDEwMjQ0NDgwMCwibm9uY2UiOiJub25jZS0xIn0.aIsI98FOXSy35y9NjrX8GusAyWyLCm2fI1BJ0p3IEVz7cj_gytVT-YG9nHv_bcn35uJJJwJd5dcgRmp8wUT6Fu_tlccD4fMWugD9XJozc-D1SP3Xj6VSmL-6-1vE9kFS9qif-kC_riMtliz7MAN7oXUDjv0ZqUqw2DXij7l87mqPK3Lpy7PjMQ5JGMwkjsp6h1Xa7uPv2fJdtEKwPlChhH2EEI8xCpwXK4aDhjAnKY9x-EbZR3pJB-Gw_fuQTVBkMDzujK1H5HMttzrfUa8Yxo66czQJ0xPxhhC_fGScBi_6Ojisauzj9HUbQiMqINQ2KSG0aisHq9Tq6ZXA5Ir6Fw"
const BAD_AUD_TOKEN = "eyJhbGciOiJSUzI1NiIsImtpZCI6InRlc3Qta2V5LTEiLCJ0eXAiOiJKV1QifQ.eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbSIsImF1ZCI6Im90aGVyLWNsaWVudCIsInN1YiI6InN1YmplY3QtMSIsImVtYWlsIjoiZml4dHVyZUBleGFtcGxlLmludmFsaWQiLCJleHAiOjQxMDI0NDQ4MDAsIm5vbmNlIjoibm9uY2UtMSJ9.cBikz8hZCrv0hkWNc0p-dIbsYY4so6kx0aEkpFm1NGOB4ZC6NYBRfsxPZUv78LABI77vi8N_xa5cvDc_5Q4A8JhZHjW5q5TKJ3MT8wHkXfFiL5Rz6KY490gU6--TusEa25iU8w7RxLnoMGsd3Lypy8UyUZshQJbvTMz1FNq54mYmjWNbxojv5Z4xWOHN_DEbNuvmJAV6ZkifPY6KaxBNFx5SEo034Tvi4Np9x-FTWjLQrT8oHTlVFPvEbr2cEedzldo9_C47AGo6OtPGNL19yGtx-bhtzkwDSe9HigWlAm0z2rf8OH14DdZyY9e1sIHyIF-p0-HEmOs6zMDHbdGxiQ"
const BAD_NONCE_TOKEN = "eyJhbGciOiJSUzI1NiIsImtpZCI6InRlc3Qta2V5LTEiLCJ0eXAiOiJKV1QifQ.eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbSIsImF1ZCI6Im9haWFwcF90ZXN0Iiwic3ViIjoic3ViamVjdC0xIiwiZW1haWwiOiJmaXh0dXJlQGV4YW1wbGUuaW52YWxpZCIsImV4cCI6NDEwMjQ0NDgwMCwibm9uY2UiOiJvdGhlci1ub25jZSJ9.VVL5ii7dLHgQlUE6DfCdu8zL-fs-IsgPKz9Q_HrKH5LavJzRvkeaL-hKMWSMM7EeuJOuaaVQFIQb9Vfs7wv7v_WDtCdVcltPoLS6udk-YOGJo_x77KBUvblWPZmdF6cXnqSUt4lt8pIUrnQi_E--Z2DmiN7LTAbVzPigmuJ-H5NmlZ8nZGW6-p2d_Cs9E0oZJ5MTnHr7k8PuSF1K310wr3Ws0PodiFT2G6SM-MDDa2nbSKItr1srS3kwRGTg3DxCwpbEWkpjiORQdO8FlTK2PqHsdVHZHQiy-xwASKgR7za_PBBZelnY0JVUGsVeqQGqpYoWpptcs4dniX7Fypyb2g"
const EXPIRED_TOKEN = "eyJhbGciOiJSUzI1NiIsImtpZCI6InRlc3Qta2V5LTEiLCJ0eXAiOiJKV1QifQ.eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbSIsImF1ZCI6Im9haWFwcF90ZXN0Iiwic3ViIjoic3ViamVjdC0xIiwiZW1haWwiOiJmaXh0dXJlQGV4YW1wbGUuaW52YWxpZCIsImV4cCI6MTAwMDAwMDAwMCwibm9uY2UiOiJub25jZS0xIn0.EWz1D1YOy70b9TVpFqznzxvZhmb1ZnGuc0Suz4CQzLWaa2kmNfNO4ALZjpN9QBvFYohQ0q7y7BWbnIwIHX2PxpLKpultD_PbU1n5Np523CgPauKnCyYDxhOe8zAjWvsEQ2YpbaDL3DwRrHmTbffRm9IsLaNZ6uIeax4uUU9mk2heU2KhAfKS-7xUDNszKW4kRWm2xoiDNJZ3iiFfn_2_5L9CsCRx9ibze17vJ201aC2LMvVEKFF-GwtySxr5V_X5CTdVnlv7cP-fYFz2qFF2O8sovB8RW-VyroJH5zME32DejA4XYIKKRG-GHhlAwcrZDXEMRSeNawqkBvyYkC8WvA"
const BAD_ISSUER_TOKEN = "eyJhbGciOiJSUzI1NiIsImtpZCI6InRlc3Qta2V5LTEiLCJ0eXAiOiJKV1QifQ.eyJpc3MiOiJodHRwczovL2V2aWwuZXhhbXBsZSIsImF1ZCI6Im9haWFwcF90ZXN0Iiwic3ViIjoic3ViamVjdC0xIiwiZW1haWwiOiJmaXh0dXJlQGV4YW1wbGUuaW52YWxpZCIsImV4cCI6NDEwMjQ0NDgwMCwibm9uY2UiOiJub25jZS0xIn0.Zsp9fMmESvflAnZj9lTa1pyJ7KXvavlmmefCcs0iTdPBGBesrxElPs5k190BYU1gQkXFy0w62lk5Zh0vyQ2n5hn2lBN2_S9rHGOEzheIMG4NmeURxChN5zDifWFapDvBgNP9mB4WU3zCz5agOwAWdvfOvCKZHcAODDFL3CeOKB6WjL4UHt1ySQr28IFRykmb_u9YgFS8Bw0Cga7ZxdX9_bJCV5IhK2jh8B_1mJI_Rxtf7F9tXIjqyNl4DCBW9v4piIl7ZkiHQpd7W81Cu1OUt7aFv67CkOD70tUtM-wKblEi9d3001BhUSP5diSPwifUyIci0hukfvVtPAG9fL2GJw"
const WRONG_KID_TOKEN = "eyJhbGciOiJSUzI1NiIsImtpZCI6Im90aGVyLWtleS0xIiwidHlwIjoiSldUIn0.eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbSIsImF1ZCI6Im9haWFwcF90ZXN0Iiwic3ViIjoic3ViamVjdC0xIiwiZW1haWwiOiJmaXh0dXJlQGV4YW1wbGUuaW52YWxpZCIsImV4cCI6NDEwMjQ0NDgwMCwibm9uY2UiOiJub25jZS0xIn0.YuNLjwDr9-aCcFtQcacH69wiXhG1V_FT62dFRzasMct5L-wAi_gz1PIGZLjIQvfexGr9wExCVchnr2uLTc8qZLYfDl_X2f7Ar3pO3ZHx4e5owh4rdpcdgkTbF_Y1AZIWfj0h1mHdIpwcDzgvVC1Z9JyIqlwcf1QRVxI_XS8DetJaGD2RTMsasFIuoiSN3LCt1DoYQxI_eryste08frsSEwPgs26LDDuAYnAJ4Jm_FPxRhizNifryqEBmwf7RwlCbwtls59vMBITzUpYiwhnLy1XY7IvGh9Nggh8_S-bVFXFMvHxu-h2CnDkzP-AlBlfkd1FNDVeZJBkaRkz6S2Rc_A"

type Captured = {authorization: List[Any], body: Str, target: Str}

proc b64url(text: Str) -> Str {
  var out = bytes.from_text(text).base64().replace("+", with: "-").replace("/", with: "_")
  while out.ends_with("=") { out = out.byte_slice(0, length: out.byte_len() - 1) }
  out
}


proc payload_of(token: Str) -> Bytes {
  let parts = token.split(separator: ".")
  assert parts.len() == 3
  var standard = parts[1].replace("-", with: "+").replace("_", with: "/")
  while standard.count_chars() % 4 != 0 { standard += "=" }
  standard.base64_decode() ?? b""
}

proc jwt(claims: Map[Any]) -> Str {
  f"{b64url("{\"alg\":\"none\"}")}.{b64url(json.encode(claims)?)}.sig"
}

proc read_request(conn: TcpConnection) -> Result[Captured, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  let auth_headers: List[Any] = collect {
    for h in head.headers {
      yield h.value when h.name.lower() == "authorization"
    }
  }
  var body = raw[head.consumed..]
  if !sizes.is_empty() {
    while body.len() < sizes[0] {
      let part = conn.recv(8192)?
      assert !part.is_empty()
      body = bytes.concat([body, part])
    }
  }
  Ok(Captured(authorization: auth_headers, body: body.utf8() ?? "", target: head.target))
}

proc reply(conn: TcpConnection, status: Int, content_type: Str, body: Str) {
  let head = f"HTTP/1.1 {status} OK\r\nContent-Type: {content_type}\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
  let _ = conn.send(bytes.from_text(head))
  let _ = conn.send(bytes.from_text(body))
  let _ = conn.close()
}

test subscription_authorize_url_and_token_validation {
  let url = auth.authorize_url("https://auth.openai.com", "dynamic_agent_client", "urn:uuid:11111111-2222-4333-8444-555555555555", "http://127.0.0.1:1455/auth/callback", "state-1", "nonce-1", "challenge-1", null, null)?
  assert url.starts_with("https://auth.openai.com/api/accounts/authorize?")
  let q = url.find("?") ?? 0
  let pairs = auth.decode_pairs(url[q + 1..])
  let fields = {pair.name: pair.value for pair in pairs}
  assert fields.get("client_id")? == "dynamic_agent_client"
  assert fields.get("agent_name_hint")? == "XFX"
  assert fields.get("ext_agent_host_id")? == "urn:uuid:11111111-2222-4333-8444-555555555555"
  assert fields.get("redirect_uri")? == "http://127.0.0.1:1455/auth/callback"
  assert fields.get("scope")? == "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
  assert fields.get("resource")? == "https://api.openai.com/v1"
  assert fields.get("state")? == "state-1" and fields.get("nonce")? == "nonce-1"
  assert fields.get("code_challenge_method")? == "S256" and fields.get("code_challenge")? == "challenge-1"
  assert fields.get("response_type")? == "code"
  let returning = auth.authorize_url("https://auth.openai.com", "oaiapp_saved", "urn:uuid:11111111-2222-4333-8444-555555555555", "http://127.0.0.1:54521/auth/callback", "state-2", "nonce-2", "challenge-2", "id-hint", "fixture@example.invalid")?
  let rq = returning.find("?") ?? 0
  let rfields = {pair.name: pair.value for pair in auth.decode_pairs(returning[rq + 1..])}
  assert rfields.get("client_id")? == "oaiapp_saved" and !("agent_name_hint" in rfields)
  assert rfields.get("id_token_hint")? == "id-hint" and rfields.get("login_hint")? == "fixture@example.invalid"
  let pkce = auth.pkce_pair()?
  assert pkce.verifier.count_chars() >= 43 and pkce.challenge.count_chars() == 43
  assert pkce.challenge != pkce.verifier

  let jwks = rs256.parse_jwks(json.decode(TEST_JWKS)?)?
  let wrong_jwks = rs256.parse_jwks(json.decode(OTHER_JWKS)?)?
  let now = time.now()
  let identity = auth.validate_id_token(GOOD_TOKEN, jwks, "oaiapp_test", "nonce-1", now)?
  assert identity.subject == "subject-1" and identity.email == "fixture@example.invalid" and identity.audience == "oaiapp_test"
  assert identity.issuer == "https://auth.openai.com" and identity.exp == 4102444800
  assert auth.validate_id_token(WRONG_KID_TOKEN, jwks, "oaiapp_test", "nonce-1", now) is Err(_)
  assert auth.validate_id_token(GOOD_TOKEN, wrong_jwks, "oaiapp_test", "nonce-1", now) is Err(_)
  let token_parts = GOOD_TOKEN.split(separator: ".")
  let signature = token_parts[2]
  let flipped = if signature.starts_with("a") { "b" } else { "a" }
  let tampered = token_parts[0] + "." + token_parts[1] + "." + flipped + signature[1..]
  assert tampered != GOOD_TOKEN
  let range_bytes = bytes.from_ints([255 for _ in range(256)])?
  let out_of_range = token_parts[0] + "." + token_parts[1] + "." + b64url(range_bytes.decode_lossy())
  assert auth.validate_id_token(out_of_range, jwks, "oaiapp_test", "nonce-1", now) is Err(_)
  let bad_padding = token_parts[0] + "." + token_parts[1] + "." + signature[0..signature.count_chars() - 2] + "A"
  assert auth.validate_id_token(bad_padding, jwks, "oaiapp_test", "nonce-1", now) is Err(_)
  let duplicate_jwks = rs256.parse_jwks({keys: [{kty: "RSA", kid: "test-key-1", use: "sig", alg: "RS256", n: "mBRMVIv7l_fPLPIldVDl82i-dYCv3xn2l4TDbztBiMWwbJAwH4XnYxOhqDCCSr0DPFcYrPw1qRp0_IMGBENTVqHGTYZSF0OA1mRvN0aORxDAnlKsKt-4-XOgWy_RBFv1eJgc_XSlIOH8YNfQmtY0bsegF5d03AA0ID_Kn7RIVXL1rbqYw1AYBjiYqi7HUsorAsd8F9iR5riJdMwXsmDhBOSDC-Zfh7yR7oduXp-zcLTgmuvsWqT8jY2CZ4OOqyOZ71TcisdC1vnVRrh7cRlMDEntjOFfc-0rz_Y8BsKuz-DnH0zWx3Age2H7Mk9B8dw1rzJToRiHtJOTY99-Y-H8uQ", e: "AQAB"}, {kty: "RSA", kid: "test-key-1", use: "sig", alg: "RS256", n: "mBRMVIv7l_fPLPIldVDl82i-dYCv3xn2l4TDbztBiMWwbJAwH4XnYxOhqDCCSr0DPFcYrPw1qRp0_IMGBENTVqHGTYZSF0OA1mRvN0aORxDAnlKsKt-4-XOgWy_RBFv1eJgc_XSlIOH8YNfQmtY0bsegF5d03AA0ID_Kn7RIVXL1rbqYw1AYBjiYqi7HUsorAsd8F9iR5riJdMwXsmDhBOSDC-Zfh7yR7oduXp-zcLTgmuvsWqT8jY2CZ4OOqyOZ71TcisdC1vnVRrh7cRlMDEntjOFfc-0rz_Y8BsKuz-DnH0zWx3Age2H7Mk9B8dw1rzJToRiHtJOTY99-Y-H8uQ", e: "AQAB"}]})?
  assert auth.validate_id_token(GOOD_TOKEN, duplicate_jwks, "oaiapp_test", "nonce-1", now) is Err(_)
  assert auth.validate_id_token_claims(payload_of(GOOD_TOKEN), "oaiapp_test", "nonce-1", now, expected_issuer: "https://other.example") is Err(_)
  assert auth.validate_id_token(GOOD_TOKEN, jwks, "", "nonce-1", now) is Err(_)
  let alg_none = jwt({iss: "https://auth.openai.com", aud: "oaiapp_test", sub: "subject-1", exp: 4102444800, nonce: "nonce-1"})
  assert auth.validate_id_token(alg_none, jwks, "oaiapp_test", "nonce-1", now) is Err(_)
  let hs_header = b64url("{\"alg\":\"HS256\",\"kid\":\"test-key-1\"}") + "." + b64url("{}") + ".sig"
  assert auth.validate_id_token(hs_header, jwks, "oaiapp_test", "nonce-1", now) is Err(_)
  let good_claims = auth.validate_id_token_claims(payload_of(GOOD_TOKEN), "oaiapp_test", "nonce-1", now)?
  assert good_claims.subject == "subject-1"
  assert auth.validate_id_token_claims(payload_of(EXPIRED_TOKEN), "oaiapp_test", "nonce-1", now) is Err(_)
  assert auth.validate_id_token_claims(payload_of(BAD_NONCE_TOKEN), "oaiapp_test", "nonce-1", now) is Err(_)
  assert auth.validate_id_token_claims(payload_of(BAD_AUD_TOKEN), "oaiapp_test", "nonce-1", now) is Err(_)
  assert auth.validate_id_token_claims(payload_of(BAD_ISSUER_TOKEN), "oaiapp_test", "nonce-1", now) is Err(_)
}

test subscription_login_stores_private_credentials_and_status_redacts_tokens {
  tempdir dir {
    let state = dir / "state"
    let listener = net.listen("127.0.0.1", 0)?
    let token_port = listener.port
    let auth_base = f"http://127.0.0.1:{token_port}"
    let start = auth.begin_login(state, auth_base, 0)?
    assert start.url.starts_with(auth_base + "/api/accounts/authorize?")
    assert start.redirect_uri.starts_with("http://127.0.0.1:") and start.redirect_uri.ends_with("/auth/callback")
    let login = auth.LoginStart(url: start.url, state: start.state, nonce: "nonce-1", verifier: start.verifier, redirect_uri: start.redirect_uri, auth_base: start.auth_base, client: start.client, listener: start.listener, port: start.port)
    let token_body = json.encode({access_token: "access-token-canary", refresh_token: "refresh-token-canary", id_token: GOOD_TOKEN, token_type: "Bearer", expires_in: 3600, scope: "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"})?
    let discovery_body = json.encode({issuer: "https://auth.openai.com", jwks_uri: auth_base + "/jwks.json"})?
    let callback_target = f"/auth/callback?code=code-1&state={start.state}&client_id=oaiapp_test"
    let jobs = [0, 1, 2] |> par-map(jobs: 3) { |index|
      if index == 0 {
        var captured_form = ""
        var served = 0
        while served < 3 {
          let conn = listener.accept(timeout: 25s)?
          let captured = read_request(conn)?
          if captured.target == "/.well-known/openid-configuration" {
            reply(conn, 200, "application/json", discovery_body)
          } else if captured.target == "/jwks.json" {
            reply(conn, 200, "application/json", TEST_JWKS)
          } else {
            captured_form = captured.body
            reply(conn, 200, "application/json", token_body)
          }
          served += 1
        }
        json.encode({body: captured_form})?
      } else if index == 1 {
        var connected = null
        var tries = 0
        while tries < 100 {
          if let Ok(found) = net.connect("127.0.0.1", start.port, 2s) {
            connected = found
            break
          } else {
            time.sleep(50ms)
            tries += 1
          }
        }
        guard let conn = connected else { fail "callback listener never came up" }
        let _ = conn.send(bytes.from_text(f"GET {callback_target} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"))
        var raw = b""
        loop {
          let part = conn.recv(4096)?
          break when part.is_empty()
          raw = bytes.concat([raw, part])
          break when raw.len() > 8192
        }
        raw.utf8() ?? ""
      } else {
        json.encode(auth.finish_login(state, login, 30000)?)?
      }
    }
    let token_request: Map[Any] = json.decode(jobs[0])?.require()?
    let sent_form = token_request.get("body")?.require(Str)?
    assert "grant_type=authorization_code" in sent_form
    assert "code=code-1" in sent_form and "client_id=oaiapp_test" in sent_form
    assert f"code_verifier={start.verifier}" in sent_form
    assert "resource=https%3A%2F%2Fapi.openai.com%2Fv1" in sent_form
    assert "Signed in" in jobs[1]
    let stored: Map[Any] = json.decode(jobs[2])?.require()?
    assert stored.get("subject")? == "subject-1" and stored.get("plan_usage")? == true
    let status = auth.status(state)?
    assert status.get("configured")? == true and status.get("plan_usage")? == true
    let host = status.get("host_id")?.require(Str)?
    assert host.starts_with("urn:uuid:")
    let status_text = json.encode(status)?
    assert !("access-token-canary" in status_text) and !("refresh-token-canary" in status_text) and !("id_token" in status_text)
    let account = status.get("account")?.require(Map[Any])?
    assert account.get("subject")? == "subject-1" and account.get("client_id")? == "oaiapp_test"
    let dir_path = state / "subscription"
    let dir_info = dir_path.metadata()?
    assert dir_info.mode.bit_and(0o777) == 0o700
    let creds_path = dir_path / "credentials.json"
    let creds_info = creds_path.metadata()?
    assert creds_info.mode.bit_and(0o777) == 0o600
    assert "access-token-canary" in creds_path.read_text()?
    assert auth.logout(state)? == true
    assert auth.logout(state)? == false
    let after = auth.status(state)?
    assert after.get("configured")? == false
    assert !("access-token-canary" in creds_path.read_text()?)
    assert !("refresh-token-canary" in creds_path.read_text()?)
  }
}

test subscription_login_failure_stores_nothing_and_reports_failure {
  tempdir dir {
    let state = dir / "state"
    let listener = net.listen("127.0.0.1", 0)?
    let token_port = listener.port
    let auth_base = f"http://127.0.0.1:{token_port}"
    let start = auth.begin_login(state, auth_base, 0)?
    let login = auth.LoginStart(url: start.url, state: start.state, nonce: "nonce-1", verifier: start.verifier, redirect_uri: start.redirect_uri, auth_base: start.auth_base, client: start.client, listener: start.listener, port: start.port)
    let bad_token = jwt({iss: auth_base, aud: "oaiapp_test", sub: "subject-1", exp: time.now() / 1000 + 3600, nonce: "nonce-1"})
    let token_body = json.encode({access_token: "access-token-canary", refresh_token: "refresh-token-canary", id_token: bad_token, token_type: "Bearer", expires_in: 3600, scope: "openid chatgpt.tokens.use.direct"})?
    let discovery_body = json.encode({issuer: "https://auth.openai.com", jwks_uri: auth_base + "/jwks.json"})?
    let callback_target = f"/auth/callback?code=code-1&state={start.state}&client_id=oaiapp_test"
    let jobs = [0, 1, 2] |> par-map(jobs: 3) { |index|
      if index == 0 {
        var served = 0
        while served < 3 {
          let conn = listener.accept(timeout: 25s)?
          let captured = read_request(conn)?
          if captured.target == "/.well-known/openid-configuration" {
            reply(conn, 200, "application/json", discovery_body)
          } else if captured.target == "/jwks.json" {
            reply(conn, 200, "application/json", TEST_JWKS)
          } else {
            reply(conn, 200, "application/json", token_body)
          }
          served += 1
        }
        "served"
      } else if index == 1 {
        var connected = null
        var tries = 0
        while tries < 100 {
          if let Ok(found) = net.connect("127.0.0.1", start.port, 2s) {
            connected = found
            break
          } else {
            time.sleep(50ms)
            tries += 1
          }
        }
        guard let conn = connected else { fail "callback listener never came up" }
        let _ = conn.send(bytes.from_text(f"GET {callback_target} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"))
        var raw = b""
        loop {
          let part = conn.recv(4096)?
          break when part.is_empty()
          raw = bytes.concat([raw, part])
          break when raw.len() > 8192
        }
        raw.utf8() ?? ""
      } else {
        match auth.finish_login(state, login, 30000) {
          Ok(_) => "unexpected:ok"
          Err(problem) => "error:" + problem.message
        }
      }
    }
    assert "Sign-in failed" in jobs[1]
    assert jobs[2].starts_with("error:") and "unsupported JWT algorithm" in jobs[2]
    let status = auth.status(state)?
    assert status.get("configured")? == false
    let credentials_text = (state / "subscription/credentials.json").read_text()?
    assert !("access-token-canary" in credentials_text) and !("refresh-token-canary" in credentials_text)
    assert !("gpt-x" in jobs[1])
  }
}

test subscription_broker_forwards_responses_and_rotates_refresh_token {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = e"XSH_MODULE_PATH"?
  tempdir dir {
    let state = dir / "state"
    let fx = dir / "fx"
    let key_path = dir / "broker.key"
    let host = "urn:uuid:11111111-2222-4333-8444-555555555555"
    let credentials = {v: 1, host_id: host, active: 0, accounts: [{issuer: "https://auth.openai.com", subject: "subject-1", email: "fixture@example.invalid", client_id: "oaiapp_test", ext_agent_host_id: host, scopes: ["openid", "chatgpt.tokens.use.direct"], tokens: {access_token: "stale-access", refresh_token: "refresh-1", id_token: "", token_type: "Bearer", expires_at: 1, earliest_refresh_at: null}}]}
    let fs_root = fs.open_root(dir)?
    fs_root.mkdir(p"state/subscription", mode: 0o700, parents: true)
    fs_root.write_atomic(p"state/subscription/credentials.json", json.encode(credentials)?, mode: 0o600, replace: "regular_or_absent")
    let token_listener = net.listen("127.0.0.1", 0)?
    let token_port = token_listener.port
    let api_listener = net.listen("127.0.0.1", 0)?
    let api_port = api_listener.port
    let pid_file = dir / "broker.pid"
    let script = f"echo $$ > '{pid_file}'; exec env -i HOME='{dir}' FX_HOME='{fx}' XFX_STATE_HOME='{state}' TMPDIR='{dir}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{root}/src:{modules}' '{xsh}' '{root}/src/main.xsh' subscription broker --key-file '{key_path}' --port 0 --auth-base 'http://127.0.0.1:{token_port}' --api-base 'http://127.0.0.1:{api_port}/v1'"
    let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", script]), 60s)?
    let first_line = child.read_stdout_line(65536, timeout: 20s)?
    guard let ready = first_line else { fail "broker produced no readiness line" }
    let ready_text = ready.utf8() ?? ""
    assert "listening on 127.0.0.1:" in ready_text
    let colon = ready_text.trim().find(":") ?? -1
    assert colon > 0
    let broker_port = json.decode(ready_text.trim()[colon + 1..])?.require(Int)?
    var key = ""
    var tries = 0
    while tries < 100 {
      if key_path.exists() ?? { |_| false } {
        let key_text = key_path.read_text()?
        key = key_text.trim()
        break when !key.is_empty()
      }
      time.sleep(50ms)
      tries += 1
    }
    assert key.count_chars() == 64
    let key_mode = key_path.metadata()?.mode.bit_and(0o777)
    assert key_mode == 0o600
    let events = "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp-live\",\"model\":\"gpt-x\",\"status\":\"in_progress\"}}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp-live\",\"model\":\"gpt-x\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":5,\"output_tokens\":2}}}\n\n"
    let jobs = [0, 1, 2] |> par-map(jobs: 3) { |index|
      if index == 0 {
        let conn = token_listener.accept(timeout: 25s)?
        let captured = read_request(conn)?
        reply(conn, 200, "application/json", json.encode({access_token: "fresh-access", refresh_token: "refresh-2", id_token: "", token_type: "Bearer", expires_in: 3600, scope: "chatgpt.tokens.use.direct"})?)
        json.encode({body: captured.body})?
      } else if index == 1 {
        let catalog_reply = "{\"models\":[{\"slug\":\"gpt-x\",\"display_name\":\"GPT X\",\"visibility\":\"list\"},{\"slug\":\"gpt-limited\",\"display_name\":\"GPT Limited\",\"visibility\":\"list\"}]}"
        let catalog_conn = api_listener.accept(timeout: 25s)?
        let captured_catalog = read_request(catalog_conn)?
        reply(catalog_conn, 200, "application/json", catalog_reply)
        let first = api_listener.accept(timeout: 25s)?
        let captured_one = read_request(first)?
        reply(first, 200, "text/event-stream", events)
        let second = api_listener.accept(timeout: 25s)?
        let captured_two = read_request(second)?
        reply(second, 200, "application/json", catalog_reply)
        let stream_failed = api_listener.accept(timeout: 25s)?
        let captured_failed = read_request(stream_failed)?
        let failed_events = "data: {\"type\":\"response.failed\",\"response\":{\"id\":\"resp-f\",\"model\":\"gpt-x\",\"status\":\"failed\",\"error\":{\"code\":\"subscription_sharing_user_not_eligible\",\"message\":\"not eligible\"}}}\n\n"
        reply(stream_failed, 200, "text/event-stream", failed_events)
        let third = api_listener.accept(timeout: 25s)?
        let captured_three = read_request(third)?
        reply(third, 429, "application/json", "{\"error\":{\"code\":\"subscription_sharing_usage_limit_exceeded\",\"message\":\"plan limit reached\"}}")
        json.encode({catalog_auth: captured_catalog.authorization, catalog_target: captured_catalog.target, one_auth: captured_one.authorization, one_target: captured_one.target, one_body: captured_one.body, two_auth: captured_two.authorization, two_target: captured_two.target, three_auth: captured_three.authorization, three_target: captured_three.target, failed_auth: captured_failed.authorization, failed_target: captured_failed.target})?
      } else {
        let base = f"http://127.0.0.1:{broker_port}"
        let headers = [{name: "Authorization", value: "Bearer " + key}, {name: "Content-Type", value: "application/json"}]
        let responses = net.request({method: "POST", url: base + "/v1/responses", headers: headers, body: bytes.from_text("{\"model\":\"gpt-x\"}"), redirects: 0, timeout: 20s, max_body_bytes: 65536})?
        let models = net.request({method: "GET", url: base + "/v1/models", headers: headers, body: b"", redirects: 0, timeout: 20s, max_body_bytes: 65536})?
        let wrong_headers = [{name: "Authorization", value: "Bearer wrong-key"}, {name: "Content-Type", value: "application/json"}]
        let unauthorized = net.request({method: "POST", url: base + "/v1/responses", headers: wrong_headers, body: bytes.from_text("{}"), redirects: 0, timeout: 20s, max_body_bytes: 65536})?
        let other = net.request({method: "POST", url: base + "/v1/chat/completions", headers: headers, body: bytes.from_text("{}"), redirects: 0, timeout: 20s, max_body_bytes: 65536})?
        let unlisted = net.request({method: "POST", url: base + "/v1/responses", headers: headers, body: bytes.from_text("{\"model\":\"gpt-unlisted\"}"), redirects: 0, timeout: 20s, max_body_bytes: 65536})?
        let stream_failed = net.request({method: "POST", url: base + "/v1/responses", headers: headers, body: bytes.from_text("{\"model\":\"gpt-x\"}"), redirects: 0, timeout: 20s, max_body_bytes: 65536})?
        let mid_credentials = (state / "subscription/credentials.json").read_text()?
        let limited = net.request({method: "POST", url: base + "/v1/responses", headers: headers, body: bytes.from_text("{\"model\":\"gpt-limited\"}"), redirects: 0, timeout: 20s, max_body_bytes: 65536})?
        json.encode({responses_status: responses.status, responses_body: responses.body.utf8() ?? "", models_status: models.status, models_body: models.body.utf8() ?? "", unauthorized_status: unauthorized.status, other_status: other.status, unlisted_status: unlisted.status, unlisted_body: unlisted.body.utf8() ?? "", failed_status: stream_failed.status, failed_body: stream_failed.body.utf8() ?? "", mid_stop: mid_credentials, limited_status: limited.status, limited_body: limited.body.utf8() ?? ""})?
      }
    }
    let pid_text = pid_file.read_text()?
    let pid = json.decode(pid_text.trim())?.require(Int)?
    let _ = process.kill(pid, signal: "TERM")
    let token_request: Map[Any] = json.decode(jobs[0])?.require()?
    let sent_form = token_request.get("body")?.require(Str)?
    assert "grant_type=refresh_token" in sent_form and "refresh_token=refresh-1" in sent_form and "client_id=oaiapp_test" in sent_form
    let upstream: Map[Any] = json.decode(jobs[1])?.require()?
    assert upstream.get("one_auth")?.require(List[Any])?.len() == 1
    let one_auth = upstream.get("one_auth")?.require(List[Any])?
    assert one_auth[0].require(Str)? == "Bearer fresh-access"
    let one_auth_text = json.encode(one_auth)?
    assert !("stale-access" in one_auth_text)
    assert "fresh-access" in one_auth_text
    assert upstream.get("catalog_target")? == "/v1/models"
    let catalog_auth = upstream.get("catalog_auth")?.require(List[Any])?
    assert catalog_auth[0].require(Str)? == "Bearer fresh-access"
    assert upstream.get("one_target")? == "/v1/responses" and upstream.get("two_target")? == "/v1/models"
    assert upstream.get("three_target")? == "/v1/responses"
    let two_auth = upstream.get("two_auth")?.require(List[Any])?
    assert two_auth[0].require(Str)? == "Bearer fresh-access"
    let client_result: Map[Any] = json.decode(jobs[2])?.require()?
    assert client_result.get("responses_status")? == 200
    let responses_body = client_result.get("responses_body")?.require(Str)?
    assert "response.completed" in responses_body and "resp-live" in responses_body
    assert client_result.get("models_status")? == 200
    let models_body = client_result.get("models_body")?.require(Str)?
    assert "gpt-x" in models_body
    assert client_result.get("unauthorized_status")? == 401
    assert client_result.get("other_status")? == 404
    assert client_result.get("failed_status")? == 200
    let failed_body = client_result.get("failed_body")?.require(Str)?
    assert "subscription_sharing_user_not_eligible" in failed_body
    let mid_stop = client_result.get("mid_stop")?.require(Str)?
    assert "subscription_sharing_user_not_eligible" in mid_stop and "\"kind\":\"ineligible\"" in mid_stop
    assert client_result.get("unlisted_status")? == 403
    let unlisted_body = client_result.get("unlisted_body")?.require(Str)?
    assert "model_not_entitled" in unlisted_body
    assert client_result.get("limited_status")? == 429
    let limited_body = client_result.get("limited_body")?.require(Str)?
    assert "subscription_sharing_usage_limit_exceeded" in limited_body
    let saved = auth.read(state)?
    guard let fields = saved else { fail "credentials missing" }
    guard let account = auth.active_account(fields) else { fail "account missing" }
    let tokens = auth.tokens_of(account)
    assert tokens.get("access_token")? == "fresh-access"
    assert tokens.get("refresh_token")? == "refresh-2"
    let saved_text = (state / "subscription/credentials.json").read_text()?
    assert !("stale-access" in saved_text)
    let status = auth.status(state)?
    let limits = status.get("limits")?.require(Map[Any])?
    assert limits.get("known")? == false
    let event = limits.get("last_event")?.require(Map[Any])?
    assert event.get("code")? == "subscription_sharing_usage_limit_exceeded"
    assert event.get("kind")? == "plan_limit" and event.get("status")? == 429
    assert auth.logout(state)? == true
    let signed_out = auth.status(state)?
    assert signed_out.get("configured")? == false
    let signed_out_entitlement = signed_out.get("entitlement")?.require(Map[Any])?
    assert signed_out_entitlement.get("cached")? == false
    let signed_out_limits = signed_out.get("limits")?.require(Map[Any])?
    assert signed_out_limits.get("last_event")? == null
    let after_text = (state / "subscription/credentials.json").read_text()?
    assert !("subscription_sharing_usage_limit_exceeded" in after_text) and !("gpt-x" in after_text) and !("fresh-access" in after_text)
  }
}
