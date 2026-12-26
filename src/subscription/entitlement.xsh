##! Trusted-side ChatGPT plan entitlement catalog: model discovery parsing.

const MAX_MODELS = 1000
const MAX_SLUG_CHARS = 128
const MAX_NAME_CHARS = 256

## One model entry visible in the account catalog (GET /v1/models, visibility "list").
export type CatalogModel = {slug: Str, display_name: Str}

proc text_of(value: Any) -> Str? {
  if let Ok(found) = value.require(Str) { found } else { null }
}

## Parse a GET /v1/models document; keep visibility "list" rows in server order, first slug wins.
export proc parse_catalog(document: Any) -> Result[List[CatalogModel], Error] {
  let root = document.require(Map[Any])?
  let raw = root.get("models")?.require(List[Any])?
  fail "model catalog is too large" when raw.len() > MAX_MODELS
  let models = collect {
    var seen = []
    for entry in raw {
      let fields = entry.require(Map[Any])?
      let visibility = text_of(fields.get("visibility") ?? null) ?? ""
      continue unless visibility == "list"
      let slug = text_of(fields.get("slug") ?? null) ?? ""
      fail "model catalog entry has no slug" if slug.is_empty() or slug.count_chars() > MAX_SLUG_CHARS
      continue when slug in seen
      seen += [slug]
      let label = text_of(fields.get("display_name") ?? null) ?? ""
      fail "model catalog display name too long" when label.count_chars() > MAX_NAME_CHARS
      let display_name = if label.is_empty() { slug } else { label }
      yield CatalogModel(slug:, display_name:)
    }
  }
  Ok(models)
}

