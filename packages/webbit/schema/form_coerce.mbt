///|
fn form_is_strict_decimal_int(raw : String) -> Bool {
  let chars = raw.to_array()
  if chars.length() == 0 {
    return false
  }
  let start = if chars[0] == '-' { 1 } else { 0 }
  if start >= chars.length() {
    return false
  }
  for i = start; i < chars.length(); i = i + 1 {
    if chars[i] < '0' || chars[i] > '9' {
      return false
    }
  }
  true
}

///|
fn form_prop_schema(input_schema : Json, key : String) -> Json? {
  guard input_schema is Object(m) else { return None }
  guard m.get("properties") is Some(Object(props)) else { return None }
  props.get(key)
}

///|
fn form_required_set(input_schema : Json) -> Set[String] {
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
fn form_array_item_schema(schema_opt : Json?) -> Json? {
  let unwrapped = match schema_opt {
    Some(s) => Some(unwrap_nullable_schema(s))
    None => None
  }
  match unwrapped {
    Some(Object(m)) if m.get("type") == Some(Json::string("array")) =>
      m.get("items")
    _ => None
  }
}

///|
fn form_is_non_string_scalar(schema_opt : Json?) -> Bool {
  let effective = match schema_opt {
    Some(s) => Some(unwrap_nullable_schema(s))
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
fn form_coerce_scalar(
  raw : String,
  schema_opt : Json?,
  pointer : String,
) -> Result[Json, FieldError] {
  let effective = match schema_opt {
    Some(s) => Some(unwrap_nullable_schema(s))
    None => None
  }
  let ty = match effective {
    Some(Object(m)) => m.get("type")
    _ => None
  }
  match ty {
    Some(String("integer")) => {
      if !form_is_strict_decimal_int(raw) {
        return Err({
          pointer,
          code: "type.expected_integer",
          message: "expected decimal integer parameter",
        })
      }
      try @string.parse_int(raw) catch {
        _ =>
          Err({
            pointer,
            code: "type.expected_integer",
            message: "expected decimal integer parameter",
          })
      } noraise {
        i => Ok(Json::number(i.to_double()))
      }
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
/// Canonical schema-guided coercion from HTML form `(name, value)` pairs plus
/// route `path_params` into a JSON object matching `input_schema`.
/// Shared by `http::decode_form_input` and `core::App::verify` WebMCP form
/// round-trip verification so static and runtime semantics never drift.
///
/// Key invariants:
/// - Rejects any `reserved_keys` declared as schema properties.
/// - Detects path/body key conflicts against raw submitted names BEFORE empty-value omission.
/// - Omits `""` ONLY for declared properties (`pschema is Some(_)`) that are non-required
///   or required non-string scalars; undeclared/unknown empty fields are preserved so strict
///   schema decoding reports `field.unknown`.
pub fn coerce_form_pairs(
  pairs : Array[(String, String)],
  input_schema : Json,
  path_params~ : Map[String, String] = Map([]),
  reserved_keys~ : Array[String] = ["_csrf"],
) -> Result[Json, Array[FieldError]] {
  guard input_schema is Object(schema_map) else {
    return Err([
      {
        pointer: "",
        code: "type.expected_object",
        message: "form input schema must be a JSON object schema",
      },
    ])
  }
  if schema_map.get("properties") is Some(Object(props)) {
    for rk in reserved_keys {
      if props.contains(rk) {
        return Err([
          {
            pointer: join_pointer("", rk),
            code: "input.reserved_field_conflict",
            message: "schema declares reserved form field '\{rk}'",
          },
        ])
      }
    }
  }
  let required = form_required_set(input_schema)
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
  let errs : Array[FieldError] = []
  for k, vals in grouped {
    let ptr = join_pointer("", k)
    let pschema = form_prop_schema(input_schema, k)
    match form_array_item_schema(pschema) {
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
          let elem_ptr = join_pointer(ptr, idx.to_string())
          match form_coerce_scalar(raw_v, Some(item_schema), elem_ptr) {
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
          // Omit "" ONLY for declared properties so unknown fields (pschema == None)
          // remain present and trigger `field.unknown` in strict schema decoding.
          if pschema is Some(_) &&
            raw == "" &&
            (!required.contains(k) || form_is_non_string_scalar(pschema)) {
            continue
          }
          match form_coerce_scalar(raw, pschema, ptr) {
            Ok(jv) => merged[k] = jv
            Err(e) => errs.push(e)
          }
        }
    }
  }
  for k, raw_v in path_params {
    let ptr = join_pointer("", k)
    // Check raw submitted `grouped` keys BEFORE omission so e.g. blank `id=`
    // alongside path param `id=7` is still rejected as a duplicate conflict.
    if grouped.contains(k) || merged.contains(k) {
      errs.push({
        pointer: ptr,
        code: "input.duplicate_conflict",
        message: "parameter '\{k}' supplied in both path and form body",
      })
      continue
    }
    match form_coerce_scalar(raw_v, form_prop_schema(input_schema, k), ptr) {
      Ok(jv) => merged[k] = jv
      Err(e) => errs.push(e)
    }
  }
  if errs.length() > 0 {
    return Err(errs)
  }
  Ok(Json::object(merged))
}

///|
fn format_json_scalar_for_form(val : Json) -> Result[String, String] {
  match val {
    String(s) => Ok(s)
    True => Ok("true")
    False => Ok("false")
    Number(n, ..) => {
      let i = n.to_int()
      if i.to_double() == n {
        Ok(i.to_string())
      } else {
        Ok(n.to_string())
      }
    }
    Null =>
      Err("JSON null cannot be represented losslessly in HTML form fields")
    Object(_) =>
      Err("nested JSON object cannot be represented in HTML form fields")
    Array(_) =>
      Err("nested JSON array cannot be represented in HTML form fields")
  }
}

///|
fn form_prefill_fault(pointer : String) -> FieldError {
  {
    pointer,
    code: "form.lossy_prefill",
    message: "prefilled value at '\{pointer}' would change when its form control is submitted",
  }
}

///|
/// Mirrors `render_op_form`: string enums and booleans render as `<select>`.
fn form_select_options(prop_schema : Json?) -> Array[String]? {
  guard prop_schema is Some(s) else { return None }
  guard unwrap_nullable_schema(s) is Object(m) else { return None }
  if m.get("enum") is Some(Array(items)) && !items.is_empty() {
    let out : Array[String] = []
    let mut all_strings = true
    for item in items {
      match item {
        String(v) => out.push(v)
        _ => all_strings = false
      }
    }
    if all_strings {
      return Some(out)
    }
  }
  if m.get("type") == Some(Json::string("boolean")) {
    Some(["true", "false"])
  } else {
    None
  }
}

///|
/// Single-line inputs strip newlines, form submission normalizes them in
/// option values, and HTML cannot carry NUL.
fn form_text_control_loses(raw : String) -> Bool {
  for ch in raw {
    if ch == '\r' || ch == '\n' || ch == '\u{0000}' {
      return true
    }
  }
  false
}

///|
/// A number input clears invalid or non-finite text before FormData sees it.
/// The empty string is a valid blank control, including an array placeholder.
pub fn form_number_control_accepts(raw : String) -> Bool {
  if raw == "" {
    return true
  }
  guard raw =~ re"^-?([0-9]+([.][0-9]+)?|[.][0-9]+)([eE][+\-]?[0-9]+)?$" else {
    return false
  }
  try @string.parse_double(raw) catch {
    _ => false
  } noraise {
    n => !n.is_inf() && !n.is_nan()
  }
}

///|
/// The pairs that the controls rendered for `rows` submit, or the pointer of the
/// first row its control cannot hold. Array `rows` include their placeholder row.
fn form_control_pairs(
  key : String,
  prop_schema : Json?,
  rows : Array[String],
  draft~ : Bool = false,
) -> Result[Array[(String, String)], FieldError] {
  let ptr = join_pointer("", key)
  let item = form_array_item_schema(prop_schema)
  let is_array = item is Some(_)
  let numeric = match (if is_array { item } else { prop_schema }) {
    Some(s) =>
      match unwrap_nullable_schema(s) {
        { "type": String("integer" | "number"), .. } => true
        _ => false
      }
    None => false
  }
  for idx, raw in rows {
    if form_text_control_loses(raw) ||
      (!draft && numeric && !form_number_control_accepts(raw)) {
      let at = if is_array { join_pointer(ptr, idx.to_string()) } else { ptr }
      return Err(form_prefill_fault(at))
    }
  }
  if is_array {
    return Ok(rows.map(raw => (key, raw)))
  }
  let raw = if rows.is_empty() { "" } else { rows[0] }
  match form_select_options(prop_schema) {
    Some(options) if !options.contains(raw) => Ok([(key, "")])
    _ => Ok([(key, raw)])
  }
}

///|
fn form_prop_default(prop_schema : Json) -> Json? {
  if prop_schema is Object(m) && m.get("default") is Some(d) {
    return Some(d)
  }
  match unwrap_nullable_schema(prop_schema) {
    Object(m) => m.get("default")
    _ => None
  }
}

///|
fn form_json_same(a : Json, b : Json) -> Bool {
  match (a, b) {
    (Number(x, ..), Number(y, ..)) => x == y
    (Array(xs), Array(ys)) => {
      if xs.length() != ys.length() {
        return false
      }
      for i, x in xs {
        if !form_json_same(x, ys[i]) {
          return false
        }
      }
      true
    }
    _ => a == b
  }
}

///|
/// Business prefill for one field: `explicit` rows win, a missing key falls back
/// to the published default. Returns the rows to render, or `None` when nothing
/// is prefilled.
fn form_business_rows(
  input_schema : Json,
  key : String,
  prop_schema : Json,
  explicit : Array[String]?,
  recode : (Json) -> Json?,
) -> Result[Array[String]?, FieldError] {
  let ptr = join_pointer("", key)
  let default_val = form_prop_default(prop_schema)
  let is_array = form_array_item_schema(Some(prop_schema)) is Some(_)
  // The value the caller means, and the rows that display it.
  let (expected, shown) : (Json, Array[String]) = match explicit {
    // Zero scalar rows mean missing. A supplied empty array is a real value.
    Some(rows) if is_array || !rows.is_empty() =>
      match form_array_item_schema(Some(prop_schema)) {
        Some(item_schema) => {
          let items : Array[Json] = []
          for idx, raw in rows {
            match
              form_coerce_scalar(
                raw,
                Some(item_schema),
                join_pointer(ptr, idx.to_string()),
              ) {
              Ok(v) => items.push(v)
              Err(e) => return Err(form_prefill_fault(e.pointer))
            }
          }
          (Json::array(items), rows)
        }
        None => {
          if rows.length() > 1 {
            return Err(form_prefill_fault(ptr))
          }
          match form_coerce_scalar(rows[0], Some(prop_schema), ptr) {
            Ok(v) => (v, rows)
            Err(_) => return Err(form_prefill_fault(ptr))
          }
        }
      }
    _ =>
      match default_val {
        None | Some(Null) => return Ok(None)
        Some(Array(items)) => {
          let rows : Array[String] = []
          for idx, item in items {
            match format_json_scalar_for_form(item) {
              Ok(s) => rows.push(s)
              Err(_) =>
                return Err(
                  form_prefill_fault(join_pointer(ptr, idx.to_string())),
                )
            }
          }
          (Json::array(items), rows)
        }
        Some(d) =>
          match format_json_scalar_for_form(d) {
            Ok(s) => (d, [s])
            Err(_) => return Err(form_prefill_fault(ptr))
          }
      }
  }
  if is_array && shown.search_by(s => s == "") is Some(idx) {
    return Err(form_prefill_fault(join_pointer(ptr, idx.to_string())))
  }
  let display = if is_array { [..shown, ""] } else { shown }
  let pairs = match form_control_pairs(key, Some(prop_schema), display) {
    Ok(p) => p
    Err(e) => return Err(e)
  }
  let submitted = match coerce_form_pairs(pairs, input_schema) {
    Ok(Object(obj)) => obj.get(key)
    Ok(_) => None
    Err(errs) => return Err(form_prefill_fault(errs[0].pointer))
  }
  let effective = match submitted {
    Some(v) => Some(v)
    None => default_val
  }
  // A rejected value cannot silently commit. Keep it editable, but check
  // the canonical wire value of every field the decoder would accept.
  let canonical = effective.map(v => recode(v).unwrap_or(v))
  match canonical {
    Some(actual) if form_json_same(expected, actual) => Ok(Some(display))
    Some(Array(actual)) if expected is Array(wanted) && submitted is Some(_) => {
      let mut idx = 0
      while idx < wanted.length() &&
            idx < actual.length() &&
            form_json_same(wanted[idx], actual[idx]) {
        idx += 1
      }
      Err(form_prefill_fault(join_pointer(ptr, idx.to_string())))
    }
    _ => Err(form_prefill_fault(ptr))
  }
}

///|
/// The rows each rendered form control shows, checked so that an unedited
/// submission decodes to the value being shown.
///
/// - Business prefill (`draft=false`): an explicit `values` entry wins and a
///   missing key falls back to the field's published default. Every prefilled
///   field must survive its control, the submission, `coerce_form_pairs`, and
///   default filling unchanged, or this returns `form.lossy_prefill` with the
///   field or array element pointer.
/// - Draft redisplay (`draft=true`): `values` are the raw submitted rows (see
///   `form_pairs_to_values`). They keep their order, blanks, and text, and get
///   no defaults. Only characters a single-line control cannot hold are rejected.
///
/// Arrays get a blank row unless the draft already ends in one. Secret
/// fields and `skip` keys (route path parameters) never echo a value.
pub fn[T] form_prefill_rows(
  input : Schema[T],
  values : Map[String, Array[String]],
  draft~ : Bool = false,
  skip~ : Set[String] = Set([]),
) -> Result[Map[String, Array[String]], FieldError] {
  let out : Map[String, Array[String]] = Map([])
  let declaration = input.declaration.force()
  let input_schema = declaration.json
  guard input_schema is Object(m) &&
    m.get("properties") is Some(Object(props)) &&
    declaration.recode_fields is Some(codecs) else {
    return Ok(out)
  }
  for key, prop_schema in props {
    if skip.contains(key) {
      continue
    }
    let is_array = form_array_item_schema(Some(prop_schema)) is Some(_)
    let blank : Array[String] = if is_array { [""] } else { [] }
    if json_contains_write_only(prop_schema) {
      out[key] = blank
      continue
    }
    if draft {
      let rows = values.get(key).unwrap_or([]).copy()
      if is_array && (rows.is_empty() || rows[rows.length() - 1] != "") {
        rows.push("")
      }
      if form_control_pairs(key, Some(prop_schema), rows, draft=true) is Err(e) {
        return Err(e)
      }
      out[key] = rows
    } else {
      match
        form_business_rows(
          input_schema,
          key,
          prop_schema,
          values.get(key),
          codecs[key],
        ) {
        Ok(Some(rows)) => out[key] = rows
        Ok(None) => out[key] = blank
        Err(e) => return Err(e)
      }
    }
  }
  Ok(out)
}

///|
/// Verify that an input sample round-trips identically through HTML form
/// projection (`encode -> form controls + path_params -> coerce_form_pairs -> decode`).
pub fn[T : Eq] Schema::roundtrips_via_form(
  self : Schema[T],
  sample : T,
  path_params : Set[String],
) -> Result[Unit, String] {
  let encoded = self.encode(sample)
  guard encoded is Object(obj) else {
    return Err("form round-trip requires an object root input")
  }
  let input_schema = self.declaration.force().json
  let pairs : Array[(String, String)] = []
  let path_map : Map[String, String] = Map([])
  for k, v in obj {
    if path_params.contains(k) {
      match format_json_scalar_for_form(v) {
        Ok(s) => path_map[k] = s
        Err(msg) => return Err("path param '\{k}': \{msg}")
      }
      continue
    }
    let rows : Array[String] = []
    match v {
      Array(items) => {
        for item in items {
          match format_json_scalar_for_form(item) {
            Ok(s) => rows.push(s)
            Err(msg) => return Err("array field '\{k}': \{msg}")
          }
        }
        // Mirror render_op_form's trailing blank array input so required empty
        // arrays (`[]`) round-trip identically to real browser form submissions.
        rows.push("")
      }
      other =>
        match format_json_scalar_for_form(other) {
          Ok(s) => rows.push(s)
          Err(msg) => return Err("field '\{k}': \{msg}")
        }
    }
    match form_control_pairs(k, form_prop_schema(input_schema, k), rows) {
      Ok(control_pairs) => pairs.append(control_pairs)
      Err(e) =>
        return Err(
          "field '\{e.pointer}' cannot be shown unchanged in its form control",
        )
    }
  }
  let coerced = match
    coerce_form_pairs(pairs, input_schema, path_params=path_map) {
    Ok(j) => j
    Err(errs) => {
      let msg = errs.map(e => "\{e.pointer}:\{e.code}").join(", ")
      return Err("form coercion failed: \{msg}")
    }
  }
  match self.decode(coerced) {
    Ok(decoded) =>
      if decoded == sample {
        Ok(())
      } else {
        Err(
          "input sample changed after HTML form round-trip (e.g. empty optional string, empty array element, or null)",
        )
      }
    Err(errs) => {
      let msg = errs.map(e => "\{e.pointer}:\{e.code}").join(", ")
      Err("form-coerced sample failed schema decode: \{msg}")
    }
  }
}
