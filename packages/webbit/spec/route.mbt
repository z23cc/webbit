///|
/// Match already decoded segments, returning captures and the specificity
/// score used by the HTTP dispatcher and by strict sample verification.
pub fn match_segments(
  pattern : Array[RouteSegment],
  actual : Array[String],
) -> (Map[String, String], Int32)? {
  if pattern.length() != actual.length() {
    return None
  }
  let params : Map[String, String] = Map([])
  let mut score = 0
  for idx, seg in pattern {
    let value = actual[idx]
    match seg {
      Static(lit) => if lit == value { score += 2 } else { return None }
      Param(name) => {
        params[name] = value
        score += 1
      }
    }
  }
  Some((params, score))
}

///|
/// Expand a template into decoded segments and separate the remaining
/// fields for query or JSON encoding. No sample values appear in errors.
pub fn split_http_input(
  pattern : Array[RouteSegment],
  input : Json,
) -> Result[(Array[String], Map[String, Json]), String] {
  guard input is Object(fields) else { return Err("expected an object") }
  let rest = fields.copy()
  let actual = []
  for seg in pattern {
    match seg {
      Static(literal) => actual.push(literal)
      Param(name) => {
        guard fields.get(name) is Some(v) &&
          @schema.url_scalar(v) is Some(raw) &&
          raw != "" &&
          raw != "." &&
          raw != ".." else {
          return Err(@schema.join_pointer("", name) + " invalid path parameter")
        }
        actual.push(raw)
        rest.remove(name)
      }
    }
  }
  Ok((actual, rest))
}
