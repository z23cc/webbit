///|
/// Validate `base_path` as empty or a strict same-origin path prefix:
/// - Must start with `/`
/// - No control characters, `?`, `#`, `\`, or `%` (prevents `%2e%2e` dot-segment normalization drift)
/// - No empty segments (`//` or trailing `/`) and no `.` or `..` segments
fn is_safe_base_path(base_path : String) -> Bool {
  if base_path == "" {
    return true
  }
  if !base_path.has_prefix("/") || base_path == "/" {
    return false
  }
  for ch in base_path {
    let code = ch.to_int()
    if code < 0x20 ||
      code == 0x7f ||
      ch == '?' ||
      ch == '#' ||
      ch == '\\' ||
      ch == '%' {
      return false
    }
  }
  if base_path.has_suffix("/") {
    return false
  }
  let mut first = true
  for part in base_path.split("/") {
    if first {
      first = false
      continue
    }
    let seg = part.to_owned()
    if seg == "" || seg == "." || seg == ".." {
      return false
    }
  }
  true
}

///|
fn is_rfc3986_unreserved(b : Byte) -> Bool {
  let v = b.to_int()
  (v >= 'A'.to_int() && v <= 'Z'.to_int()) ||
  (v >= 'a'.to_int() && v <= 'z'.to_int()) ||
  (v >= '0'.to_int() && v <= '9'.to_int()) ||
  v == '-'.to_int() ||
  v == '.'.to_int() ||
  v == '_'.to_int() ||
  v == '~'.to_int()
}

///|
/// Percent-encode one path segment or query component with the RFC 3986
/// unreserved set, so `/`, `?`, `#`, `&`, `=` and `%` can never leak structure.
fn percent_encode_component(raw : String) -> String {
  let bytes = @utf8.encode(raw)
  let sb = StringBuilder()
  for b in bytes {
    if is_rfc3986_unreserved(b) {
      sb.write_char(Int32::unsafe_to_char(b.to_int()))
    } else {
      let v = b.to_int()
      sb.write_char('%')
      sb.write_char(form_hex_digit((v >> 4) & 0x0f))
      sb.write_char(form_hex_digit(v & 0x0f))
    }
  }
  sb.to_string()
}

///|
/// Decide how a client proves that omitting a query field is lossless when
/// projecting a safe / bodyless request (`GET`, `HEAD`, `DELETE`).
///
/// URL query strings carry no marker for JSON `null` or an empty array, so a
/// field holding either value can only be emitted by omission — and omission is
/// lossless only when the server decodes the omitted key back to that exact
/// value.
pub(all) enum QueryOmissionPolicy {
  /// Typed clients delegate to `Schema::query_pairs`, which reads the schema's
  /// private frozen defaults and therefore can prove a lossless omission.
  SchemaPairs(
    (Map[String, Json], Set[String]) -> Result[
      Array[(String, String)],
      @schema.FieldError,
    ],
  )
  /// Dynamic clients hold no schema and therefore no omission proof, so an
  /// explicit `null` or `[]` is rejected. An empty string `""` stays a real
  /// query value and always emits a pair.
  StrictRejectNullAndEmptyArray
}

///|
/// Emit unescaped query pairs without any default-driven omission proof.
/// Mirrors `Schema::query_pairs` except that `null` and `[]` are always
/// rejected instead of being compared against a frozen default.
fn strict_query_pairs(
  fields : Map[String, Json],
  excluded : Set[String],
) -> Result[Array[(String, String)], @schema.FieldError] {
  let pairs : Array[(String, String)] = []
  for name, value in fields {
    if excluded.contains(name) {
      continue
    }
    if value is Null || value is Array([]) {
      return Err({
        pointer: @schema.join_pointer("", name),
        code: if value is Null {
          "query.null"
        } else {
          "query.empty_array"
        },
        message: "query field '\{name}' cannot be represented losslessly by omission",
      })
    }
    let items = match value {
      Array(xs) => xs
      _ => [value]
    }
    for index, item in items {
      guard @schema.url_scalar(item) is Some(text) else {
        let field = @schema.join_pointer("", name)
        return Err({
          pointer: if value is Array(_) {
            @schema.join_pointer(field, index.to_string())
          } else {
            field
          },
          code: "query.non_scalar",
          message: "query field '\{name}' requires finite scalar values",
        })
      }
      pairs.push((name, text))
    }
  }
  Ok(pairs)
}

///|
/// Project an already-encoded JSON input object onto its same-origin HTTP
/// `(verb, url, body?)` matching `webbit/http`'s `merge_http_input` wire
/// contract:
/// - `{param}` segments are percent-encoded strictly (rejecting empty, `.`, or `..`).
/// - Safe / bodyless methods (`GET`, `HEAD`, `DELETE`) encode remaining scalar/array
///   fields into the URL query string with `body = None`, failing closed when an
///   unprovable omission is required (see `QueryOmissionPolicy`).
/// - Body methods (`POST`, `PUT`, `PATCH`) send remaining fields as a JSON object body.
pub fn project_http_request(
  bind : @spec.HttpBind,
  fields : Map[String, Json],
  query_policy : QueryOmissionPolicy,
  base_path~ : String = "",
) -> Result[(@spec.HttpMethod, String, Json?), @spec.Fault] {
  if !is_safe_base_path(base_path) {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "",
            code: "http.unsafe_base_path",
            message: "base_path must be empty or a normalized same-origin path prefix without '?', '#', '..', or trailing '/'",
          },
        ],
        code="http.unsafe_base_path",
        message="base_path must be a normalized same-origin path prefix",
      ),
    )
  }
  let segments = match @spec.parse_route_path(bind.path) {
    Ok(segs) => segs
    Err(msg) =>
      return Err(
        @spec.Fault::validation(
          [{ pointer: "", code: "http.invalid_route_path", message: msg, }],
          code="http.invalid_route_path",
          message=msg,
        ),
      )
  }
  let path_keys : Set[String] = Set([])
  let path_parts : Array[String] = []
  for seg in segments {
    match seg {
      Static(lit) => path_parts.push(lit)
      Param(param) => {
        path_keys.insert(param)
        let raw_val = match fields.get(param) {
          Some(v) =>
            match @schema.url_scalar(v) {
              Some(s) => s
              None =>
                return Err(
                  @spec.Fault::validation([
                    {
                      pointer: @schema.join_pointer("", param),
                      code: "http.non_scalar_path_param",
                      message: "path parameter '\{param}' must be a finite scalar value",
                    },
                  ]),
                )
            }
          None =>
            return Err(
              @spec.Fault::validation([
                {
                  pointer: @schema.join_pointer("", param),
                  code: "field.required",
                  message: "missing required path parameter '\{param}'",
                },
              ]),
            )
        }
        if raw_val == "" || raw_val == "." || raw_val == ".." {
          return Err(
            @spec.Fault::validation([
              {
                pointer: @schema.join_pointer("", param),
                code: "http.invalid_path_param",
                message: "path parameter '\{param}' must not be empty, '.', or '..'",
              },
            ]),
          )
        }
        path_parts.push(percent_encode_component(raw_val))
      }
    }
  }
  let concrete_path = if path_parts.is_empty() {
    if base_path == "" {
      "/"
    } else {
      base_path
    }
  } else {
    "\{base_path}/" + path_parts.join("/")
  }
  let uses_body = bind.verb == Post || bind.verb == Put || bind.verb == Patch
  if uses_body {
    let body_map : Map[String, Json] = Map([])
    for k, v in fields {
      if !path_keys.contains(k) {
        body_map[k] = v
      }
    }
    Ok((bind.verb, concrete_path, Some(Json::object(body_map))))
  } else {
    let emitted = match query_policy {
      SchemaPairs(pairs_of) => pairs_of(fields, path_keys)
      StrictRejectNullAndEmptyArray => strict_query_pairs(fields, path_keys)
    }
    let query_parts = match emitted {
      Err(e) => {
        let code = if e.code == "query.empty_array" {
          "http.unrepresentable_empty_array"
        } else {
          "http.unrepresentable_query_param"
        }
        return Err(
          @spec.Fault::validation([{ ..e, code, }], code~, message=e.message),
        )
      }
      Ok(pairs) =>
        pairs.map(pair => {
          percent_encode_component(pair.0) +
          "=" +
          percent_encode_component(pair.1)
        })
    }
    let full_url = if query_parts.is_empty() {
      concrete_path
    } else {
      "\{concrete_path}?" + query_parts.join("&")
    }
    Ok((bind.verb, full_url, None))
  }
}

///|
/// Project a typed `OpSpec` input value onto its same-origin HTTP
/// `(verb, url, body?)` via `project_http_request` with the schema-proved
/// `SchemaPairs` omission policy.
pub fn[I, O, E] build_op_http_request(
  spec : @spec.OpSpec[I, O, E],
  input : I,
  base_path~ : String = "",
) -> Result[(@spec.HttpMethod, String, Json?), @spec.Fault] {
  guard spec.http is Some(http_bind) else {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "",
            code: "http.missing_http_bind",
            message: "operation '\{spec.name}' has no HttpBind",
          },
        ],
        code="http.missing_http_bind",
        message="operation '\{spec.name}' has no HttpBind",
      ),
    )
  }
  if !is_safe_base_path(base_path) {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "",
            code: "http.unsafe_base_path",
            message: "base_path must be empty or a normalized same-origin path prefix without '?', '#', '..', or trailing '/'",
          },
        ],
        code="http.unsafe_base_path",
        message="base_path must be a normalized same-origin path prefix",
      ),
    )
  }
  let encoded = spec.input.encode(input)
  guard encoded is Object(fields) else {
    return Err(
      @spec.Fault::validation([
        {
          pointer: "",
          code: "type.expected_object",
          message: "HTTP-bound operation input must encode as a JSON object",
        },
      ]),
    )
  }
  project_http_request(
    http_bind,
    fields,
    SchemaPairs((f, excluded) => spec.input.query_pairs(f, excluded)),
    base_path~,
  )
}

///|
/// Parse an RFC 9457 `application/problem+json` response into a structured
/// `@spec.Fault`, falling back cleanly to a status-derived `Fault` when the
/// body is absent or non-JSON (such as a proxy 502 page).
///
/// Pass the operation's `effect` so the status-code fallback can tell a refusal
/// apart from a write that may have landed. A `408` or `5xx` without a Problem
/// body proves nothing about a non-`ReadOnly` request: the peer never reported
/// whether it committed, so the fallback keeps its code and category but reports
/// `write_outcome = Unknown` and stops automatic retries. An explicit
/// server-sent Problem always wins, and a `ReadOnly` operation or an omitted
/// `effect` keeps the plain status-derived fault.
pub fn parse_fault_json(
  status : Int32,
  raw_opt : Json?,
  effect? : @spec.Effect,
) -> @spec.Fault {
  if raw_opt is Some(raw) {
    if @spec.Fault::from_json(raw, fallback_status=status) is Some(fault) {
      return fault
    }
  }
  let fallback = status_fallback_fault(status)
  if effect is Some(e) && e != ReadOnly && (status == 408 || status >= 500) {
    @spec.Fault::outcome_unknown(
      code=fallback.code,
      category=fallback.category,
      message=fallback.message,
    )
  } else {
    fallback
  }
}

///|
fn status_fallback_fault(status : Int32) -> @spec.Fault {
  match @spec.FaultCategory::from_http_status(status) {
    Validation =>
      @spec.Fault::validation(
        [],
        code="http.validation_failed",
        message="HTTP \{status} validation error",
      )
    Unauthorized =>
      @spec.Fault::unauthorized("HTTP \{status} authentication required")
    Forbidden => @spec.Fault::forbidden("HTTP \{status} forbidden")
    NotFound =>
      @spec.Fault::not_found(
        code="http.not_found",
        message="HTTP \{status} not found",
      )
    MethodNotAllowed => @spec.Fault::method_not_allowed([])
    Conflict =>
      @spec.Fault::conflict(
        code="http.conflict",
        message="HTTP \{status} conflict",
      )
    RateLimited =>
      @spec.Fault::rate_limited(
        "HTTP \{status} rate limited",
        code="http.rate_limited",
      )
    Transient =>
      @spec.Fault::transient(
        code="http.transient",
        message="HTTP \{status} transient server error",
      )
    Internal => @spec.Fault::internal("HTTP \{status} internal server error")
  }
}
