///|
fn media_type_is_json(content_type : String) -> Bool {
  let base = match content_type.split(";").head() {
    Some(part) => part.trim().to_owned().to_lower()
    None => content_type.trim().to_owned().to_lower()
  }
  base == "application/json" || base.has_suffix("+json")
}

///|
fn prop_schema(input_schema : Json, key : String) -> Json? {
  guard input_schema is Object(m) else { return None }
  guard m.get("properties") is Some(Object(props)) else { return None }
  props.get(key)
}

///|
fn coerce_scalar(
  raw : String,
  schema_opt : Json?,
  pointer : String,
) -> Result[Json, @schema.FieldError] {
  let ty = match schema_opt {
    Some(Object(m)) => m.get("type")
    _ => None
  }
  match ty {
    Some(String("integer")) =>
      try @string.parse_int(raw) catch {
        _ =>
          Err({
            pointer,
            code: "type.expected_integer",
            message: "expected integer parameter",
          })
      } noraise {
        i => Ok(Json::number(i.to_double()))
      }
    Some(String("number")) =>
      try @string.parse_double(raw) catch {
        _ =>
          Err({
            pointer,
            code: "type.expected_number",
            message: "expected number parameter",
          })
      } noraise {
        n =>
          if n.is_nan() || n.is_inf() {
            Err({
              pointer,
              code: "number.not_finite",
              message: "expected finite number parameter",
            })
          } else {
            Ok(Json::number(n))
          }
      }
    Some(String("boolean")) =>
      match raw {
        "true" => Ok(Json::boolean(true))
        "false" => Ok(Json::boolean(false))
        _ =>
          Err({
            pointer,
            code: "type.expected_boolean",
            message: "expected boolean ('true' or 'false')",
          })
      }
    _ => Ok(Json::string(raw))
  }
}

///|
fn is_array_schema(schema_opt : Json?) -> Json? {
  match schema_opt {
    Some(Object(m)) if m.get("type") == Some(Json::string("array")) =>
      m.get("items")
    _ => None
  }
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
      match req.header("content-type") {
        Some(ct) if media_type_is_json(ct) => ()
        _ =>
          return Err(
            @spec.Fault::validation(
              [
                {
                  pointer: "",
                  code: "http.unsupported_content_type",
                  message: "unsafe HTTP requests with a body must send Content-Type: application/json",
                },
              ],
              code="http.unsupported_content_type",
              message="Content-Type must be application/json",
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

  let grouped_query : Map[String, Array[String]] = Map([])
  for pair in req.query {
    match grouped_query.get(pair.0) {
      Some(arr) => arr.push(pair.1)
      None => grouped_query[pair.0] = [pair.1]
    }
  }

  for k, vals in grouped_query {
    let ptr = @schema.join_pointer("", k)
    let pschema = prop_schema(input_schema, k)
    let coerced : Json? = match is_array_schema(pschema) {
      Some(item_schema) => {
        let items : Array[Json] = []
        for idx, raw_v in vals {
          let elem_ptr = @schema.join_pointer(ptr, idx.to_string())
          match coerce_scalar(raw_v, Some(item_schema), elem_ptr) {
            Ok(jv) => items.push(jv)
            Err(e) => errs.push(e)
          }
        }
        Some(Json::array(items))
      }
      None =>
        if vals.length() > 1 {
          errs.push({
            pointer: ptr,
            code: "input.duplicate_conflict",
            message: "duplicate scalar query parameter '\{k}'",
          })
          None
        } else {
          match coerce_scalar(vals[0], pschema, ptr) {
            Ok(jv) => Some(jv)
            Err(e) => {
              errs.push(e)
              None
            }
          }
        }
    }
    if coerced is Some(jv) {
      match merged.get(k) {
        Some(existing) if existing != jv =>
          errs.push({
            pointer: ptr,
            code: "input.duplicate_conflict",
            message: "conflicting values for '\{k}' across query and body",
          })
        _ => merged[k] = jv
      }
    }
  }

  for k, raw_v in path_params {
    let ptr = @schema.join_pointer("", k)
    let pschema = prop_schema(input_schema, k)
    match coerce_scalar(raw_v, pschema, ptr) {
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

  if errs.length() > 0 {
    let has_conflict = errs
      .iter()
      .any(e => e.code == "input.duplicate_conflict")
    let code = if has_conflict {
      "input.duplicate_conflict"
    } else {
      "input.invalid"
    }
    Err(@spec.Fault::validation(errs, code~))
  } else {
    Ok(Json::object(merged))
  }
}
