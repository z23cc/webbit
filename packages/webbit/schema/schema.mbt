///|
/// A single-source bidirectional schema witness for type `T`.
/// One definition produces Draft 2020-12 JSON Schema, single-pass multi-error
/// decoding with RFC 6901 JSON Pointers, wire encoding, and secret-safe trace redaction.
pub struct Schema[T] {
  priv declaration : Lazy[Declaration]
  priv fill_defaults : ((Json) -> Json)?
  priv decode_at : (Json, String) -> Result[T, Array[FieldError]]
  priv encode_value : (T) -> Json
  priv redact_value : (T) -> Json
}

///|
/// Return an independent Draft 2020-12 description with validated, normalized defaults.
pub fn[T] Schema::json_schema(self : Schema[T]) -> Json {
  copy_json(self.declaration.force().json)
}

///|
/// Decode raw JSON into `T`, accumulating all validation failures with RFC 6901 pointers.
pub fn[T] Schema::decode(
  self : Schema[T],
  raw : Json,
) -> Result[T, Array[FieldError]] {
  let prepared = match self.fill_defaults {
    Some(fill) => fill(raw)
    None => raw
  }
  (self.decode_at)(prepared, "")
}

///|
/// Encode a typed value `T` into its canonical wire JSON representation.
pub fn[T] Schema::encode(self : Schema[T], value : T) -> Json {
  (self.encode_value)(value)
}

///|
/// Encode `value` into trace-safe JSON with every `secret` field replaced by `"[REDACTED]"`.
pub fn[T] Schema::redact(self : Schema[T], value : T) -> Json {
  (self.redact_value)(value)
}

///|
/// Return true when the root JSON Schema has `"type": "object"`.
pub fn[T] Schema::is_object(self : Schema[T]) -> Bool {
  json_schema_is_object(self.declaration.force().json)
}

///|
/// Return true when a JSON Schema description guarantees an object root
/// (`"type": "object"`). `nullable(object)` (`anyOf`) is not an object root.
pub fn json_schema_is_object(node : Json) -> Bool {
  match node {
    Object(m) => m.get("type") == Some(Json::string("object"))
    _ => false
  }
}

///|
/// Recursively inspect a JSON Schema node for any `"writeOnly": true` marker.
pub fn json_contains_write_only(node : Json) -> Bool {
  match node {
    Object(m) => {
      if m.get("writeOnly") == Some(Json::boolean(true)) {
        return true
      }
      for _, v in m {
        if json_contains_write_only(v) {
          return true
        }
      }
      false
    }
    Array(xs) => xs.iter().any(json_contains_write_only)
    _ => false
  }
}

///|
/// Return true when this schema or any nested field is marked secret (`writeOnly`).
pub fn[T] Schema::contains_secret(self : Schema[T]) -> Bool {
  json_contains_write_only(self.declaration.force().json)
}

///|
/// Unwrap a `nullable(T)` (`anyOf: [T, { "type": "null" }]`) schema node to `T`.
pub fn unwrap_nullable_schema(node : Json) -> Json {
  guard node is Object(m) else { return node }
  guard m.get("anyOf") is Some(Array(branches)) else { return node }
  let non_null : Array[Json] = []
  for b in branches {
    match b {
      Object(bm) if bm.get("type") == Some(Json::string("null")) => ()
      other => non_null.push(other)
    }
  }
  if non_null.length() == 1 {
    non_null[0]
  } else {
    node
  }
}

///|
/// Inspect whether a top-level object property exists and has a scalar JSON type
/// (`string`, `integer`, `number`, `boolean`, or `nullable` thereof) suitable for
/// URL path binding.
pub fn[T] Schema::has_scalar_property(self : Schema[T], name : String) -> Bool {
  guard self.declaration.force().json is Object(m) else { return false }
  guard m.get("properties") is Some(Object(props)) else { return false }
  guard props.get(name) is Some(raw_prop) else { return false }
  guard unwrap_nullable_schema(raw_prop) is Object(prop) else { return false }
  match prop.get("type") {
    Some(String("string"))
    | Some(String("integer"))
    | Some(String("number"))
    | Some(String("boolean")) => true
    _ => false
  }
}

///|
/// Check query scalar and array shapes. Use `Schema::query_errors` to
/// additionally check the omission semantics of a complete declaration.
pub fn is_query_bindable_schema(prop_json : Json) -> Bool {
  let unwrapped = unwrap_nullable_schema(prop_json)
  guard unwrapped is Object(m) else { return false }
  match m.get("type") {
    Some(String("string"))
    | Some(String("integer"))
    | Some(String("number"))
    | Some(String("boolean")) => true
    Some(String("array")) =>
      match m.get("items") {
        Some(item_json) =>
          match item_json {
            Object(im) =>
              match im.get("type") {
                Some(String("string"))
                | Some(String("integer"))
                | Some(String("number"))
                | Some(String("boolean")) => true
                _ => false
              }
            _ => false
          }
        None => false
      }
    _ => false
  }
}

///|
/// Return true if a JSON Schema node is a dynamic map (`type: "object"` with
/// `additionalProperties` as a schema object or `true` and no declared `properties`).
pub fn is_dynamic_map_schema(node : Json) -> Bool {
  guard node is Object(m) else { return false }
  match (m.get("type"), m.get("properties"), m.get("additionalProperties")) {
    (Some(String("object")), None, Some(Object(_))) => true
    (Some(String("object")), None, Some(True)) => true
    _ => false
  }
}

///|
/// Return true if the root schema is a dynamic map (`type: "object"` with
/// `additionalProperties` and no declared `properties`), which cannot be bound
/// as typed URL query parameters in OpenAPI or HTTP query merge.
pub fn[T] Schema::is_dynamic_map(self : Schema[T]) -> Bool {
  is_dynamic_map_schema(self.declaration.force().json)
}

///|
/// Return true if a JSON Schema property can be projected losslessly onto a
/// declarative HTML/WebMCP `<form>` control (non-nullable scalar or array of
/// non-nullable scalar; `nullable` is rejected because HTML form encoding cannot
/// distinguish JSON `null` from empty string `""`).
pub fn is_webmcp_form_bindable_schema(prop_json : Json) -> Bool {
  guard prop_json is Object(m) else { return false }
  if m.contains("anyOf") {
    return false
  }
  match m.get("type") {
    Some(String("string"))
    | Some(String("integer"))
    | Some(String("number"))
    | Some(String("boolean")) => true
    Some(String("array")) =>
      match m.get("items") {
        Some(Object(im)) =>
          if im.contains("anyOf") {
            false
          } else {
            match im.get("type") {
              Some(String("string"))
              | Some(String("integer"))
              | Some(String("number"))
              | Some(String("boolean")) => true
              _ => false
            }
          }
        _ => false
      }
    _ => false
  }
}

///|
/// List top-level object property names (excluding `excluded`, e.g. path params)
/// that cannot be represented losslessly as declarative WebMCP HTML form controls.
pub fn[T] Schema::unrepresentable_webmcp_properties(
  self : Schema[T],
  excluded : Set[String],
) -> Array[String] {
  let bad : Array[String] = []
  guard self.declaration.force().json is Object(m) else { return bad }
  guard m.get("properties") is Some(Object(props)) else { return bad }
  for k, v in props {
    if excluded.contains(k) {
      continue
    }
    if !is_webmcp_form_bindable_schema(v) {
      bad.push(k)
    }
  }
  bad
}

///|
/// List top-level object property names (excluding `excluded`, e.g. path params)
/// that cannot be represented as HTTP query parameters.
pub fn[T] Schema::unrepresentable_query_properties(
  self : Schema[T],
  excluded : Set[String],
) -> Array[String] {
  self.query_errors(excluded).map(pair => pair.0)
}

///|
fn strip_schema_defaults(schema : Json) -> Json {
  match schema {
    Object(m) => {
      let out : Map[String, Json] = Map([])
      for k, v in m {
        if k == "default" {
          continue
        }
        if k == "properties" {
          match v {
            Object(props) => {
              let clean_props : Map[String, Json] = Map([])
              for pk, pv in props {
                clean_props[pk] = strip_schema_defaults(pv)
              }
              out[k] = Json::object(clean_props)
            }
            _ => out[k] = v
          }
        } else if k == "items" || k == "additionalProperties" {
          out[k] = strip_schema_defaults(v)
        } else if k == "anyOf" || k == "oneOf" || k == "allOf" {
          match v {
            Array(items) =>
              out[k] = Json::array(items.map(strip_schema_defaults))
            _ => out[k] = v
          }
        } else {
          out[k] = v
        }
      }
      Json::object(out)
    }
    _ => schema
  }
}

///|
fn merge_schema_meta(
  base : Json,
  desc : String?,
  write_only : Bool,
  default_json : Json?,
) -> Json {
  guard base is Object(existing) else { return base }
  let out : Map[String, Json] = Map([])
  for k, v in existing {
    out[k] = v
  }
  if desc is Some(d) {
    out["description"] = Json::string(d)
  }
  if write_only {
    out["writeOnly"] = Json::boolean(true)
  }
  if default_json is Some(dj) {
    out["default"] = dj
  }
  Json::object(out)
}

///|
/// Attach or override the JSON Schema `"description"` metadata for this schema.
pub fn[T] Schema::describe(self : Schema[T], description : String) -> Schema[T] {
  {
    ..self,
    declaration: self.map_description(json => {
      merge_schema_meta(json, Some(description), false, None)
    }),
  }
}

///|
/// Mark this schema as secret: sets `"writeOnly": true`, strips nested `"default"`
/// metadata to prevent accidental leakage, and redacts values to `"[REDACTED]"`.
pub fn[T] Schema::secret(self : Schema[T]) -> Schema[T] {
  {
    ..self,
    declaration: self.map_description(json => {
      merge_schema_meta(strip_schema_defaults(json), None, true, None)
    }),
    redact_value: _ => Json::string("[REDACTED]"),
  }
}

///|
/// Attach a post-decode predicate that rejects decoded values failing `pred`
/// with a `FieldError` carrying `code` and `message` at the current pointer.
pub fn[T] Schema::refine(
  self : Schema[T],
  code~ : String,
  message~ : String,
  pred : (T) -> Bool,
) -> Schema[T] {
  {
    ..self,
    decode_at: fn(raw, pointer) {
      match (self.decode_at)(raw, pointer) {
        Err(errs) => Err(errs)
        Ok(v) =>
          if pred(v) {
            Ok(v)
          } else {
            Err(field_err(pointer, code, message))
          }
      }
    },
  }
}
