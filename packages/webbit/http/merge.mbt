///|
fn is_media_token_char(ch : Char) -> Bool {
  (ch >= 'a' && ch <= 'z') ||
  (ch >= '0' && ch <= '9') ||
  ch == '-' ||
  ch == '.' ||
  ch == '+' ||
  ch == '_'
}

///|
/// Return `true` when `content_type` parses as RFC 9110 `application/json` or a
/// structured-syntax `type/subtype+json` media type (ignoring parameters).
pub fn is_json_content_type(content_type : String) -> Bool {
  let base = match content_type.split(";").head() {
    Some(part) => part.trim().to_owned().to_lower()
    None => content_type.trim().to_owned().to_lower()
  }
  let parts : Array[String] = []
  for part in base.split("/") {
    parts.push(part.to_owned())
  }
  if parts.length() != 2 {
    return false
  }
  let major = parts[0]
  let minor = parts[1]
  if major.length() == 0 || minor.length() == 0 {
    return false
  }
  for ch in major {
    if !is_media_token_char(ch) {
      return false
    }
  }
  for ch in minor {
    if !is_media_token_char(ch) {
      return false
    }
  }
  if major == "application" && minor == "json" {
    true
  } else {
    minor.has_suffix("+json") && minor.length() > 5
  }
}

///|
fn prop_schema(input_schema : Json, key : String) -> Json? {
  guard input_schema is Object(m) else { return None }
  guard m.get("properties") is Some(Object(props)) else { return None }
  props.get(key)
}

///|
/// Normalize HTTP path parameters, query parameters, and JSON body into a single
/// canonical JSON object matching MCP argument shape. Rejects cross-source or
/// singleton key conflicts with 422 `input.duplicate_conflict`.
fn merge_http_input(
  req : HttpRequest,
  path_params : Map[String, String],
  input_schema : Json,
) -> Result[Json, @spec.Fault] {
  let merged : Map[String, Json] = Map([])
  let errs : Array[@schema.FieldError] = []

  if req.body.length() > 0 {
    if is_unsafe_method(req.verb) {
      let cts = req.headers_all("content-type")
      if cts.length() != 1 || !is_json_content_type(cts[0]) {
        return Err(
          @spec.Fault::validation(
            [
              {
                pointer: "",
                code: "http.unsupported_content_type",
                message: "unsafe HTTP requests with a body must send a single Content-Type: application/json header",
              },
            ],
            code="http.unsupported_content_type",
            message="Content-Type must be a single application/json header",
          ),
        )
      }
    }
    guard req.body_text() is Some(text) else {
      return Err(
        @spec.Fault::validation(
          [
            {
              pointer: "",
              code: "input.invalid_utf8",
              message: "request body is not valid UTF-8",
            },
          ],
          code="input.invalid_json",
          message="request body is not valid UTF-8",
        ),
      )
    }
    let parsed : Json = try
      @json.parse(text, reject_duplicate_keys=true)
    catch {
      _ =>
        return Err(
          @spec.Fault::validation(
            [
              {
                pointer: "",
                code: "input.invalid_json",
                message: "malformed JSON or duplicate JSON object key in body",
              },
            ],
            code="input.invalid_json",
            message="malformed JSON request body",
          ),
        )
    } noraise {
      v => v
    }
    guard parsed is Object(body_map) else {
      return Err(
        @spec.Fault::validation([
          {
            pointer: "",
            code: "type.expected_object",
            message: "JSON request body must be an object",
          },
        ]),
      )
    }
    for k, v in body_map {
      merged[k] = v
    }
  }

  let (query, query_errors) = @schema.coerce_query_pairs(
    req.query,
    input_schema,
  )
  for e in query_errors {
    errs.push(e)
  }
  for k, jv in query {
    match merged.get(k) {
      Some(existing) if existing != jv =>
        errs.push({
          pointer: @schema.join_pointer("", k),
          code: "input.duplicate_conflict",
          message: "conflicting values for '\{k}' across query and body",
        })
      _ => merged[k] = jv
    }
  }

  for k, raw_v in path_params {
    let ptr = @schema.join_pointer("", k)
    let pschema = prop_schema(input_schema, k)
    match @schema.coerce_url_scalar(raw_v, pschema, ptr) {
      Err(e) => errs.push(e)
      Ok(jv) =>
        match merged.get(k) {
          Some(existing) if existing != jv =>
            errs.push({
              pointer: ptr,
              code: "input.duplicate_conflict",
              message: "conflicting values for '\{k}' across path and body/query",
            })
          _ => merged[k] = jv
        }
    }
  }

  if errs.is_empty() {
    return Ok(Json::object(merged))
  }
  // Fault::validation takes its pointer from the first field error.
  if errs.search_by(e => e.code == "input.duplicate_conflict") is Some(idx) {
    if idx > 0 {
      let conflict = errs.remove(idx)
      errs.insert(0, conflict)
    }
    Err(@spec.Fault::validation(errs, code=errs[0].code))
  } else {
    Err(@spec.Fault::validation(errs))
  }
}
