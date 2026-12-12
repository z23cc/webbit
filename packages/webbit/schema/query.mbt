///|
/// Only a missing key can carry a null scalar or an empty collection. Read
/// frozen defaults privately, including defaults omitted from public metadata.
fn[T] Schema::query_defaults(self : Schema[T]) -> Map[String, Json] {
  if self.fill_defaults is Some(fill) &&
    fill(Json::empty_object()) is Object(fields) {
    fields
  } else {
    Map([])
  }
}

///|
/// Report (field name, verification code) for unrepresentable query properties.
/// Exclude the parameters already bound to path segments.
pub fn[T] Schema::query_errors(
  self : Schema[T],
  excluded : Set[String],
) -> Array[(String, String)] {
  let errors = []
  guard self.declaration.force().json is { "properties": Object(props), .. } else {
    return errors
  }
  let defaults = self.query_defaults()
  for name, prop in props {
    if excluded.contains(name) {
      continue
    }
    let missing = defaults.get(name)
    let base = unwrap_nullable_schema(prop)
    if base is { "type": "array", .. } &&
      !(base is { "minItems": Number(n, ..), .. } && n >= 1.0) &&
      missing != Some(Json::array([])) {
      errors.push((name, "verify.query_empty_array_unrepresentable"))
    } else if !is_query_bindable_schema(prop) ||
      (prop is { "anyOf": _, .. } && missing != Some(Json::null())) {
      errors.push((name, "verify.unrepresentable_query_field"))
    }
  }
  errors
}

///|
/// Format a finite scalar as a path segment or query value before escaping.
pub fn url_scalar(value : Json) -> String? {
  match value {
    String(s) => Some(s)
    True => Some("true")
    False => Some("false")
    Number(n, ..) if !n.is_nan() && !n.is_inf() =>
      if n.trunc() == n && n >= -2147483648.0 && n <= 2147483647.0 {
        Some(n.to_int().to_string())
      } else {
        Some(n.to_string())
      }
    _ => None
  }
}

///|
/// Emit unescaped query pairs. A null or empty array must decode identically
/// when omitted. Empty strings are real values and always emit a pair.
pub fn[T] Schema::query_pairs(
  self : Schema[T],
  fields : Map[String, Json],
  excluded : Set[String],
) -> Result[Array[(String, String)], FieldError] {
  let pairs = []
  let defaults = Lazy(() => self.query_defaults())
  for name, value in fields {
    if excluded.contains(name) {
      continue
    }
    if value is Null || value is Array([]) {
      if defaults.force().get(name) != Some(value) {
        return Err({
          pointer: join_pointer("", name),
          code: if value is Null {
            "query.null"
          } else {
            "query.empty_array"
          },
          message: "query field '\{name}' cannot be represented losslessly by omission",
        })
      }
      continue
    }
    let items = match value {
      Array(xs) => xs
      _ => [value]
    }
    for index, item in items {
      guard url_scalar(item) is Some(text) else {
        let field = join_pointer("", name)
        return Err({
          pointer: if value is Array(_) {
            join_pointer(field, index.to_string())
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
/// Coerce one decoded URL component according to its scalar property schema.
pub fn coerce_url_scalar(
  raw : String,
  prop : Json?,
  pointer : String,
) -> Result[Json, FieldError] {
  form_coerce_scalar(raw, prop, pointer)
}

///|
/// Decode repeated keys in arrival order. Return valid fields alongside all
/// errors so HTTP can still detect conflicts with body and path fields.
pub fn coerce_query_pairs(
  pairs : Array[(String, String)],
  schema : Json,
) -> (Map[String, Json], Array[FieldError]) {
  let grouped : Map[String, Array[String]] = Map([])
  for (name, raw) in pairs {
    match grouped.get(name) {
      Some(xs) => xs.push(raw)
      None => grouped[name] = [raw]
    }
  }
  let fields = Map([])
  let errors = []
  for name, values in grouped {
    let ptr = join_pointer("", name)
    let prop = form_prop_schema(schema, name)
    if form_array_item_schema(prop) is Some(item) {
      let items = []
      for index, raw in values {
        match
          coerce_url_scalar(
            raw,
            Some(item),
            join_pointer(ptr, index.to_string()),
          ) {
          Ok(v) => items.push(v)
          Err(e) => errors.push(e)
        }
      }
      fields[name] = Json::array(items)
    } else if values.length() > 1 {
      errors.push({
        pointer: ptr,
        code: "input.duplicate_conflict",
        message: "duplicate scalar query parameter '\{name}'",
      })
    } else {
      match coerce_url_scalar(values[0], prop, ptr) {
        Ok(v) => fields[name] = v
        Err(e) => errors.push(e)
      }
    }
  }
  (fields, errors)
}

///|
/// Check a sample against the same path and query conversions as HTTP.
/// Diagnostics name fields without interpolating their values.
pub fn[T : Eq] Schema::roundtrips_via_query(
  self : Schema[T],
  sample : T,
  path : Set[String],
) -> Result[Unit, String] {
  guard self.encode(sample) is Object(fields) else {
    return Err("expected an object")
  }
  let pairs = match self.query_pairs(fields, path) {
    Ok(pairs) => pairs
    Err(e) => return Err(e.pointer + " " + e.code)
  }
  let schema = self.declaration.force().json
  let (decoded, errors) = coerce_query_pairs(pairs, schema)
  for name in path {
    let ptr = join_pointer("", name)
    guard fields.get(name) is Some(value) &&
      url_scalar(value) is Some(raw) &&
      raw != "" &&
      raw != "." &&
      raw != ".." else {
      return Err(ptr + " invalid path parameter")
    }
    match coerce_url_scalar(raw, form_prop_schema(schema, name), ptr) {
      Ok(v) => decoded[name] = v
      Err(e) => errors.push(e)
    }
  }
  if !errors.is_empty() {
    return Err(errors[0].pointer + " " + errors[0].code)
  }
  match self.decode(Json::object(decoded)) {
    Ok(result) if result == sample => Ok(())
    Ok(result) => {
      if self.encode(result) is Object(actual) {
        for name, value in fields {
          if actual.get(name) != Some(value) {
            return Err(join_pointer("", name) + " changed on round-trip")
          }
        }
      }
      Err("object changed on round-trip")
    }
    Err(es) => Err(es.map(e => e.pointer + " " + e.code).join(", "))
  }
}
