///|
fn media_type_is_form_urlencoded(content_type : String) -> Bool {
  let base = match content_type.split(";").head() {
    Some(part) => part.trim().to_owned().to_lower()
    None => content_type.trim().to_owned().to_lower()
  }
  base == "application/x-www-form-urlencoded"
}

///|
fn form_hex_digit(n : Int32) -> Char {
  if n < 10 {
    Int32::unsafe_to_char('0'.to_int() + n)
  } else {
    Int32::unsafe_to_char('A'.to_int() + (n - 10))
  }
}

///|
fn is_form_unreserved_byte(b : Byte) -> Bool {
  let v = b.to_int()
  (v >= 'A'.to_int() && v <= 'Z'.to_int()) ||
  (v >= 'a'.to_int() && v <= 'z'.to_int()) ||
  (v >= '0'.to_int() && v <= '9'.to_int()) ||
  v == '-'.to_int() ||
  v == '_'.to_int() ||
  v == '.'.to_int() ||
  v == '*'.to_int()
}

///|
fn encode_form_component(raw : String) -> String {
  let bytes = @utf8.encode(raw)
  let sb = StringBuilder()
  for b in bytes {
    let v = b.to_int()
    if v == ' '.to_int() {
      sb.write_char('+')
    } else if is_form_unreserved_byte(b) {
      sb.write_char(Int32::unsafe_to_char(v))
    } else {
      sb.write_char('%')
      sb.write_char(form_hex_digit((v >> 4) & 0x0f))
      sb.write_char(form_hex_digit(v & 0x0f))
    }
  }
  sb.to_string()
}

///|
/// Encode key/value pairs using `application/x-www-form-urlencoded`.
pub fn encode_form_pairs(pairs : Array[(String, String)]) -> String {
  let parts : Array[String] = []
  for pair in pairs {
    parts.push(
      "\{encode_form_component(pair.0)}=\{encode_form_component(pair.1)}",
    )
  }
  parts.join("&")
}

///|
/// Build an `application/x-www-form-urlencoded` HTTP request (typically POST).
pub fn HttpRequest::form(
  verb : @spec.HttpMethod,
  path : String,
  pairs : Array[(String, String)],
  query~ : Array[(String, String)] = [],
  headers~ : Array[(String, String)] = [],
) -> HttpRequest {
  let all_headers : Array[(String, String)] = []
  let mut has_ct = false
  for pair in headers {
    let k = pair.0.to_lower()
    if k == "content-type" {
      has_ct = true
    }
    all_headers.push((k, pair.1))
  }
  if !has_ct {
    all_headers.push(("content-type", "application/x-www-form-urlencoded"))
  }
  {
    verb,
    path,
    query,
    headers: all_headers,
    body: @utf8.encode(encode_form_pairs(pairs)),
  }
}

///|
fn percent_decode_form_component(raw : String) -> Result[String, String] {
  let chars = raw.to_array()
  let bytes : Array[Byte] = []
  let mut i = 0
  while i < chars.length() {
    let ch = chars[i]
    if ch == '+' {
      bytes.push(b' ')
      i += 1
    } else if ch == '%' {
      if i + 2 >= chars.length() {
        return Err("incomplete percent-encoding in form field '\{raw}'")
      }
      match (hex_val(chars[i + 1]), hex_val(chars[i + 2])) {
        (Some(hi), Some(lo)) => {
          bytes.push(((hi << 4) | lo).to_byte())
          i += 3
        }
        _ => return Err("invalid percent-encoding in form field '\{raw}'")
      }
    } else {
      let encoded = @utf8.encode(ch.to_string())
      for b in encoded {
        bytes.push(b)
      }
      i += 1
    }
  }
  let buf = Bytes::from_array(bytes)
  try @utf8.decode(buf) catch {
    _ => Err("invalid UTF-8 sequence in percent-encoded form field")
  } noraise {
    s => Ok(s)
  }
}

///|
fn form_encoding_fault(message : String) -> @spec.Fault {
  @spec.Fault::validation(
    [{ pointer: "", code: "form.invalid_encoding", message, }],
    code="form.invalid_encoding",
    message~,
  )
}

///|
/// Strictly decode an `application/x-www-form-urlencoded` body into lossless
/// `(name, value)` pairs (`+` -> space, strict `%XX` + UTF-8 validation).
pub fn decode_form_pairs(
  body : Bytes,
) -> Result[Array[(String, String)], @spec.Fault] {
  if body.length() == 0 {
    return Ok([])
  }
  let raw_text = try @utf8.decode(body) catch {
    _ => return Err(form_encoding_fault("form body is not valid UTF-8"))
  } noraise {
    s => s
  }
  let out : Array[(String, String)] = []
  for seg_view in raw_text.split("&") {
    let seg = seg_view.to_owned()
    if seg == "" {
      continue
    }
    let chars = seg.to_array()
    let mut eq_idx : Int32? = None
    for i = 0; i < chars.length(); i = i + 1 {
      if chars[i] == '=' {
        eq_idx = Some(i)
        break
      }
    }
    let (raw_k, raw_v) = match eq_idx {
      Some(idx) => {
        let kb = StringBuilder()
        for i = 0; i < idx; i = i + 1 {
          kb.write_char(chars[i])
        }
        let vb = StringBuilder()
        for i = idx + 1; i < chars.length(); i = i + 1 {
          vb.write_char(chars[i])
        }
        (kb.to_string(), vb.to_string())
      }
      None => (seg, "")
    }
    let k = match percent_decode_form_component(raw_k) {
      Ok(s) => s
      Err(msg) => return Err(form_encoding_fault(msg))
    }
    let v = match percent_decode_form_component(raw_v) {
      Ok(s) => s
      Err(msg) => return Err(form_encoding_fault(msg))
    }
    out.push((k, v))
  }
  Ok(out)
}

///|
/// Extract a singleton form field (such as `_csrf`), rejecting duplicate occurrences
/// with `422 input.duplicate_conflict`.
pub fn extract_single_form_field(
  pairs : Array[(String, String)],
  name : String,
) -> Result[String?, @spec.Fault] {
  let mut found : String? = None
  for pair in pairs {
    if pair.0 == name {
      if found is Some(_) {
        return Err(
          @spec.Fault::validation(
            [
              {
                pointer: @schema.join_pointer("", name),
                code: "input.duplicate_conflict",
                message: "duplicate form field '\{name}' is not allowed",
              },
            ],
            code="input.duplicate_conflict",
            message="duplicate form field '\{name}'",
          ),
        )
      }
      found = Some(pair.1)
    }
  }
  Ok(found)
}

///|
fn required_field_set(input_schema : Json) -> Set[String] {
  let out : Set[String] = Set([])
  guard input_schema is Object(m) else { return out }
  guard m.get("required") is Some(Array(arr)) else { return out }
  for item in arr {
    if item is String(name) {
      out.insert(name)
    }
  }
  out
}

///|
fn is_non_string_scalar_schema(schema_opt : Json?) -> Bool {
  let effective = match schema_opt {
    Some(s) => Some(@schema.unwrap_nullable_schema(s))
    None => None
  }
  match effective {
    Some(Object(m)) =>
      match m.get("type") {
        Some(String("integer"))
        | Some(String("number"))
        | Some(String("boolean")) => true
        _ => false
      }
    _ => false
  }
}

///|
/// Coerce decoded HTML form pairs and optional route `path_params` into a JSON
/// object matching `input_schema` (so the caller can pass it directly to
/// `spec.input.decode(...)` or `app.call(...)`).
///
/// Semantics:
/// - `reserved_keys` (default `["_csrf"]`) are stripped from input and rejected if
///   also declared as schema properties.
/// - Non-required scalar fields submitted as `""` are omitted (allowing optional
///   and `req_default` fields to fall back cleanly).
/// - Required `integer`/`number`/`boolean` fields submitted as `""` are omitted
///   so `Schema::decode` emits `field.required` instead of a type mismatch.
/// - Array fields collect repeated keys and drop empty strings `""`.
/// - Duplicate scalar keys or path/body key conflicts fail with `input.duplicate_conflict`.
pub fn decode_form_input(
  pairs : Array[(String, String)],
  input_schema : Json,
  path_params~ : Map[String, String] = Map([]),
  reserved_keys~ : Array[String] = ["_csrf"],
) -> Result[Json, @spec.Fault] {
  guard input_schema is Object(schema_map) else {
    return Err(
      @spec.Fault::validation([
        {
          pointer: "",
          code: "type.expected_object",
          message: "form input schema must be a JSON object schema",
        },
      ]),
    )
  }
  if schema_map.get("properties") is Some(Object(props)) {
    for rk in reserved_keys {
      if props.contains(rk) {
        return Err(
          @spec.Fault::validation(
            [
              {
                pointer: @schema.join_pointer("", rk),
                code: "input.reserved_field_conflict",
                message: "schema declares reserved form field '\{rk}'",
              },
            ],
            code="input.reserved_field_conflict",
            message="schema declares reserved form field '\{rk}'",
          ),
        )
      }
    }
  }
  let required = required_field_set(input_schema)
  let grouped : Map[String, Array[String]] = Map([])
  for pair in pairs {
    if reserved_keys.contains(pair.0) {
      continue
    }
    match grouped.get(pair.0) {
      Some(arr) => arr.push(pair.1)
      None => grouped[pair.0] = [pair.1]
    }
  }
  let merged : Map[String, Json] = Map([])
  let errs : Array[@schema.FieldError] = []
  for k, vals in grouped {
    let ptr = @schema.join_pointer("", k)
    let pschema = prop_schema(input_schema, k)
    match is_array_schema(pschema) {
      Some(item_schema) => {
        let non_empty : Array[String] = []
        for raw_v in vals {
          if raw_v != "" {
            non_empty.push(raw_v)
          }
        }
        if non_empty.length() == 0 && !required.contains(k) {
          continue
        }
        let items : Array[Json] = []
        for idx, raw_v in non_empty {
          let elem_ptr = @schema.join_pointer(ptr, idx.to_string())
          match coerce_scalar(raw_v, Some(item_schema), elem_ptr) {
            Ok(jv) => items.push(jv)
            Err(e) => errs.push(e)
          }
        }
        merged[k] = Json::array(items)
      }
      None =>
        if vals.length() > 1 {
          errs.push({
            pointer: ptr,
            code: "input.duplicate_conflict",
            message: "duplicate form field '\{k}' is not allowed for scalar parameter",
          })
        } else {
          let raw = vals[0]
          if raw == "" &&
            (!required.contains(k) || is_non_string_scalar_schema(pschema)) {
            continue
          }
          match coerce_scalar(raw, pschema, ptr) {
            Ok(jv) => merged[k] = jv
            Err(e) => errs.push(e)
          }
        }
    }
  }
  for k, raw_v in path_params {
    let ptr = @schema.join_pointer("", k)
    if merged.contains(k) {
      errs.push({
        pointer: ptr,
        code: "input.duplicate_conflict",
        message: "parameter '\{k}' supplied in both path and form body",
      })
      continue
    }
    match coerce_scalar(raw_v, prop_schema(input_schema, k), ptr) {
      Ok(jv) => merged[k] = jv
      Err(e) => errs.push(e)
    }
  }
  if errs.length() > 0 {
    return Err(@spec.Fault::validation(errs))
  }
  Ok(Json::object(merged))
}

///|
/// Convert decoded form pairs into a `Map[String, Array[String]]` suitable for
/// re-populating `render_op_form(..., values=...)` on validation errors, excluding
/// reserved fields such as `_csrf`.
pub fn form_pairs_to_values(
  pairs : Array[(String, String)],
  reserved_keys~ : Array[String] = ["_csrf"],
) -> Map[String, Array[String]] {
  let out : Map[String, Array[String]] = Map([])
  for pair in pairs {
    if reserved_keys.contains(pair.0) {
      continue
    }
    match out.get(pair.0) {
      Some(arr) => arr.push(pair.1)
      None => out[pair.0] = [pair.1]
    }
  }
  out
}

///|
/// Enforce Origin + `Sec-Fetch-Site` check (first layer of form-POST CSRF).
fn enforce_form_post_origin(
  req : HttpRequest,
  trusted_origins : Array[String],
) -> @spec.Fault? {
  let origins = req.headers_all("origin")
  if origins.length() != 1 ||
    origins[0] == "null" ||
    !trusted_origins.contains(origins[0]) {
    return Some(
      @spec.Fault::forbidden(
        "missing or untrusted Origin header for form submission",
        code="auth.csrf_failed",
      ),
    )
  }
  for sfs in req.headers_all("sec-fetch-site") {
    if sfs.trim().to_owned().to_lower() == "cross-site" {
      return Some(
        @spec.Fault::forbidden(
          "cross-site form submission rejected by Sec-Fetch-Site",
          code="auth.csrf_failed",
        ),
      )
    }
  }
  None
}

///|
/// Enforce zero-JS HTML `<form method="post">` CSRF boundary:
/// 1. Exact single trusted non-`"null"` `Origin` header.
/// 2. Reject `Sec-Fetch-Site: cross-site` if present (absence does NOT waive Origin or `_csrf`).
/// 3. Non-blank `_csrf` token verified by caller's session-bound `verify_token` closure.
pub fn enforce_form_post_csrf(
  req : HttpRequest,
  trusted_origins : Array[String],
  form_csrf_token : String?,
  verify_token : (String) -> Bool,
) -> @spec.Fault? {
  if enforce_form_post_origin(req, trusted_origins) is Some(fault) {
    return Some(fault)
  }
  match form_csrf_token {
    Some(tok) => {
      let trimmed = tok.trim().to_owned()
      if trimmed == "" || !verify_token(trimmed) {
        Some(
          @spec.Fault::forbidden(
            "invalid _csrf form token",
            code="auth.csrf_failed",
          ),
        )
      } else {
        None
      }
    }
    None =>
      Some(
        @spec.Fault::forbidden(
          "missing _csrf form token",
          code="auth.csrf_failed",
        ),
      )
  }
}
