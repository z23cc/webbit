///|
/// A field-level validation error carrying an RFC 6901 JSON Pointer path
/// (for example `"/title"` or `"/items/0/qty"`) and a machine-readable code.
#derive(Debug, Eq)
pub(all) struct FieldError {
  pointer : String
  code : String
  message : String
}

///|
/// Escape a single JSON object key according to RFC 6901 (`~` -> `~0`, `/` -> `~1`).
pub fn escape_pointer_token(token : String) -> String {
  let buf = StringBuilder()
  for ch in token {
    match ch {
      '~' => buf.write_string("~0")
      '/' => buf.write_string("~1")
      _ => buf.write_char(ch)
    }
  }
  buf.to_string()
}

///|
/// Join a parent RFC 6901 JSON Pointer with a child segment.
pub fn join_pointer(base : String, segment : String) -> String {
  let escaped = escape_pointer_token(segment)
  if base == "" {
    "/\{escaped}"
  } else {
    "\{base}/\{escaped}"
  }
}

///|
/// A single-source bidirectional schema witness for type `T`.
/// One definition produces Draft 2020-12 JSON Schema, single-pass multi-error
/// decoding with RFC 6901 JSON Pointers, wire encoding, and secret-safe trace redaction.
pub struct Schema[T] {
  priv json_schema_value : Json
  priv decode_at : (Json, String) -> Result[T, Array[FieldError]]
  priv encode_value : (T) -> Json
  priv redact_value : (T) -> Json
}

///|
pub fn[T] Schema::json_schema(self : Schema[T]) -> Json {
  self.json_schema_value
}

///|
pub fn[T] Schema::decode(
  self : Schema[T],
  raw : Json,
) -> Result[T, Array[FieldError]] {
  (self.decode_at)(raw, "")
}

///|
pub fn[T] Schema::encode(self : Schema[T], value : T) -> Json {
  (self.encode_value)(value)
}

///|
pub fn[T] Schema::redact(self : Schema[T], value : T) -> Json {
  (self.redact_value)(value)
}

///|
/// Return true when the root JSON Schema has `"type": "object"`.
pub fn[T] Schema::is_object(self : Schema[T]) -> Bool {
  match self.json_schema_value {
    Object(m) => m.get("type") == Some(Json::string("object"))
    _ => false
  }
}

///|
/// Inspect whether a top-level object property exists and has a scalar JSON type
/// (`string`, `integer`, `number`, `boolean`) suitable for URL path binding.
pub fn[T] Schema::has_scalar_property(self : Schema[T], name : String) -> Bool {
  match self.json_schema_value {
    Object(m) =>
      match m.get("properties") {
        Some(Object(props)) =>
          match props.get(name) {
            Some(Object(p)) =>
              match p.get("type") {
                Some(String("string"))
                | Some(String("integer"))
                | Some(String("number"))
                | Some(String("boolean")) => true
                _ => false
              }
            _ => false
          }
        _ => false
      }
    _ => false
  }
}

///|
fn merge_schema_meta(
  base : Json,
  desc : String?,
  write_only : Bool,
  default_json : Json?,
) -> Json {
  match base {
    Object(existing) => {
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
    other => other
  }
}

///|
pub fn[T] Schema::describe(self : Schema[T], description : String) -> Schema[T] {
  {
    json_schema_value: merge_schema_meta(
      self.json_schema_value,
      Some(description),
      false,
      None,
    ),
    decode_at: self.decode_at,
    encode_value: self.encode_value,
    redact_value: self.redact_value,
  }
}

///|
pub fn[T] Schema::secret(self : Schema[T]) -> Schema[T] {
  {
    json_schema_value: merge_schema_meta(
      self.json_schema_value,
      None,
      true,
      None,
    ),
    decode_at: self.decode_at,
    encode_value: self.encode_value,
    redact_value: _ => Json::string("[REDACTED]"),
  }
}

///|
pub fn[T] Schema::refine(
  self : Schema[T],
  code~ : String,
  message~ : String,
  pred : (T) -> Bool,
) -> Schema[T] {
  {
    json_schema_value: self.json_schema_value,
    decode_at: fn(raw, pointer) {
      match (self.decode_at)(raw, pointer) {
        Err(errs) => Err(errs)
        Ok(v) =>
          if pred(v) {
            Ok(v)
          } else {
            Err([{ pointer, code, message, }])
          }
      }
    },
    encode_value: self.encode_value,
    redact_value: self.redact_value,
  }
}

///|
pub fn string(
  min_len? : Int32,
  max_len? : Int32,
  trim~ : Bool = false,
  desc? : String,
) -> Schema[String] {
  let obj : Map[String, Json] = Map([])
  obj["type"] = Json::string("string")
  if min_len is Some(n) {
    obj["minLength"] = Json::number(n.to_double())
  }
  if max_len is Some(n) {
    obj["maxLength"] = Json::number(n.to_double())
  }
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  {
    json_schema_value: Json::object(obj),
    decode_at: fn(raw, pointer) {
      match raw {
        String(s) => {
          let val = if trim { s.trim().to_owned() } else { s }
          let len = val.length()
          if min_len is Some(min) && len < min {
            return Err([
              {
                pointer,
                code: "string.min_length",
                message: "must be at least \{min} characters",
              },
            ])
          }
          if max_len is Some(max) && len > max {
            return Err([
              {
                pointer,
                code: "string.max_length",
                message: "must be at most \{max} characters",
              },
            ])
          }
          Ok(val)
        }
        _ =>
          Err([
            {
              pointer,
              code: "type.expected_string",
              message: "expected string",
            },
          ])
      }
    },
    encode_value: s => Json::string(s),
    redact_value: s => Json::string(s),
  }
}

///|
pub fn int(min? : Int32, max? : Int32, desc? : String) -> Schema[Int32] {
  let obj : Map[String, Json] = Map([])
  obj["type"] = Json::string("integer")
  if min is Some(n) {
    obj["minimum"] = Json::number(n.to_double())
  }
  if max is Some(n) {
    obj["maximum"] = Json::number(n.to_double())
  }
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  {
    json_schema_value: Json::object(obj),
    decode_at: fn(raw, pointer) {
      match raw {
        Number(n, ..) => {
          let i = n.to_int()
          if i.to_double() != n {
            return Err([
              {
                pointer,
                code: "type.expected_integer",
                message: "expected integer",
              },
            ])
          }
          if min is Some(lo) && i < lo {
            return Err([
              { pointer, code: "number.min", message: "must be >= \{lo}", },
            ])
          }
          if max is Some(hi) && i > hi {
            return Err([
              { pointer, code: "number.max", message: "must be <= \{hi}", },
            ])
          }
          Ok(i)
        }
        _ =>
          Err([
            {
              pointer,
              code: "type.expected_integer",
              message: "expected integer",
            },
          ])
      }
    },
    encode_value: i => Json::number(i.to_double()),
    redact_value: i => Json::number(i.to_double()),
  }
}

///|
pub fn double(min? : Double, max? : Double, desc? : String) -> Schema[Double] {
  let obj : Map[String, Json] = Map([])
  obj["type"] = Json::string("number")
  if min is Some(n) {
    obj["minimum"] = Json::number(n)
  }
  if max is Some(n) {
    obj["maximum"] = Json::number(n)
  }
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  {
    json_schema_value: Json::object(obj),
    decode_at: fn(raw, pointer) {
      match raw {
        Number(n, ..) => {
          if min is Some(lo) && n < lo {
            return Err([
              { pointer, code: "number.min", message: "must be >= \{lo}", },
            ])
          }
          if max is Some(hi) && n > hi {
            return Err([
              { pointer, code: "number.max", message: "must be <= \{hi}", },
            ])
          }
          Ok(n)
        }
        _ =>
          Err([
            {
              pointer,
              code: "type.expected_number",
              message: "expected number",
            },
          ])
      }
    },
    encode_value: n => Json::number(n),
    redact_value: n => Json::number(n),
  }
}

///|
pub fn boolean(desc? : String) -> Schema[Bool] {
  let obj : Map[String, Json] = Map([])
  obj["type"] = Json::string("boolean")
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  {
    json_schema_value: Json::object(obj),
    decode_at: fn(raw, pointer) {
      match raw {
        True => Ok(true)
        False => Ok(false)
        _ =>
          Err([
            {
              pointer,
              code: "type.expected_boolean",
              message: "expected boolean",
            },
          ])
      }
    },
    encode_value: b => Json::boolean(b),
    redact_value: b => Json::boolean(b),
  }
}

///|
/// Closed string-backed enum schema mapping wire strings to typed MoonBit enum values.
pub fn[T : Eq] enum_str(
  variants : Array[(String, T)],
  desc? : String,
) -> Schema[T] {
  let obj : Map[String, Json] = Map([])
  obj["type"] = Json::string("string")
  obj["enum"] = Json::array(variants.map(pair => Json::string(pair.0)))
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  let encode_fn = fn(val : T) -> Json {
    for pair in variants {
      if pair.1 == val {
        return Json::string(pair.0)
      }
    }
    Json::null()
  }
  {
    json_schema_value: Json::object(obj),
    decode_at: fn(raw, pointer) {
      match raw {
        String(s) => {
          for pair in variants {
            if pair.0 == s {
              return Ok(pair.1)
            }
          }
          let allowed = variants.map(p => p.0).join(", ")
          Err([
            {
              pointer,
              code: "enum.invalid",
              message: "must be one of: \{allowed}",
            },
          ])
        }
        _ =>
          Err([
            {
              pointer,
              code: "type.expected_string",
              message: "expected enum string",
            },
          ])
      }
    },
    encode_value: encode_fn,
    redact_value: encode_fn,
  }
}

///|
/// Nullable schema allowing explicit JSON `null` (`None`) or a valid `T` (`Some(v)`).
pub fn[T] nullable(inner : Schema[T], desc? : String) -> Schema[T?] {
  let obj : Map[String, Json] = Map([])
  let null_schema : Map[String, Json] = Map([])
  null_schema["type"] = Json::string("null")
  obj["anyOf"] = Json::array([
    inner.json_schema_value,
    Json::object(null_schema),
  ])
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  {
    json_schema_value: Json::object(obj),
    decode_at: fn(raw, pointer) {
      match raw {
        Null => Ok(None)
        other =>
          match (inner.decode_at)(other, pointer) {
            Ok(v) => Ok(Some(v))
            Err(es) => Err(es)
          }
      }
    },
    encode_value: v => {
      match v {
        None => Json::null()
        Some(x) => (inner.encode_value)(x)
      }
    },
    redact_value: v => {
      match v {
        None => Json::null()
        Some(x) => (inner.redact_value)(x)
      }
    },
  }
}

///|
pub fn[T] array(
  item : Schema[T],
  min_items? : Int32,
  max_items? : Int32,
  desc? : String,
) -> Schema[Array[T]] {
  let obj : Map[String, Json] = Map([])
  obj["type"] = Json::string("array")
  obj["items"] = item.json_schema_value
  if min_items is Some(n) {
    obj["minItems"] = Json::number(n.to_double())
  }
  if max_items is Some(n) {
    obj["maxItems"] = Json::number(n.to_double())
  }
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  {
    json_schema_value: Json::object(obj),
    decode_at: fn(raw, pointer) {
      match raw {
        Array(xs) => {
          let errs : Array[FieldError] = []
          if min_items is Some(lo) && xs.length() < lo {
            errs.push({
              pointer,
              code: "array.min_items",
              message: "must contain at least \{lo} items",
            })
          }
          if max_items is Some(hi) && xs.length() > hi {
            errs.push({
              pointer,
              code: "array.max_items",
              message: "must contain at most \{hi} items",
            })
          }
          let out : Array[T] = []
          for idx, elem in xs {
            let elem_ptr = join_pointer(pointer, idx.to_string())
            match (item.decode_at)(elem, elem_ptr) {
              Ok(v) => out.push(v)
              Err(es) =>
                for e in es {
                  errs.push(e)
                }
            }
          }
          if errs.length() > 0 {
            Err(errs)
          } else {
            Ok(out)
          }
        }
        _ =>
          Err([
            { pointer, code: "type.expected_array", message: "expected array", },
          ])
      }
    },
    encode_value: xs => Json::array(xs.map(x => (item.encode_value)(x))),
    redact_value: xs => Json::array(xs.map(x => (item.redact_value)(x))),
  }
}

///|
/// String-keyed JSON object map schema (`additionalProperties` with typed values).
pub fn[T] map(
  value : Schema[T],
  min_keys? : Int32,
  max_keys? : Int32,
  desc? : String,
) -> Schema[Map[String, T]] {
  let obj : Map[String, Json] = Map([])
  obj["type"] = Json::string("object")
  obj["additionalProperties"] = value.json_schema_value
  if min_keys is Some(n) {
    obj["minProperties"] = Json::number(n.to_double())
  }
  if max_keys is Some(n) {
    obj["maxProperties"] = Json::number(n.to_double())
  }
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  {
    json_schema_value: Json::object(obj),
    decode_at: fn(raw, pointer) {
      match raw {
        Object(m) => {
          let errs : Array[FieldError] = []
          let count = m.length()
          if min_keys is Some(lo) && count < lo {
            errs.push({
              pointer,
              code: "map.min_keys",
              message: "must contain at least \{lo} entries",
            })
          }
          if max_keys is Some(hi) && count > hi {
            errs.push({
              pointer,
              code: "map.max_keys",
              message: "must contain at most \{hi} entries",
            })
          }
          let out : Map[String, T] = Map([])
          for k, v in m {
            let k_ptr = join_pointer(pointer, k)
            match (value.decode_at)(v, k_ptr) {
              Ok(decoded) => out[k] = decoded
              Err(es) =>
                for e in es {
                  errs.push(e)
                }
            }
          }
          if errs.length() > 0 {
            Err(errs)
          } else {
            Ok(out)
          }
        }
        _ =>
          Err([
            {
              pointer,
              code: "type.expected_object",
              message: "expected object map",
            },
          ])
      }
    },
    encode_value: fn(m) {
      let out : Map[String, Json] = Map([])
      for k, v in m {
        out[k] = (value.encode_value)(v)
      }
      Json::object(out)
    },
    redact_value: fn(m) {
      let out : Map[String, Json] = Map([])
      for k, v in m {
        out[k] = (value.redact_value)(v)
      }
      Json::object(out)
    },
  }
}

///|
/// Empty unit object schema (`{}`) for zero-parameter operations.
pub fn empty_object(desc? : String) -> Schema[Unit] {
  let obj : Map[String, Json] = Map([])
  obj["type"] = Json::string("object")
  obj["properties"] = Json::empty_object()
  obj["additionalProperties"] = Json::boolean(false)
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  {
    json_schema_value: Json::object(obj),
    decode_at: fn(raw, pointer) {
      match raw {
        Object(m) =>
          if m.length() == 0 {
            Ok(())
          } else {
            let errs : Array[FieldError] = []
            for k, _ in m {
              errs.push({
                pointer: join_pointer(pointer, k),
                code: "field.unknown",
                message: "unexpected field '\{k}'",
              })
            }
            Err(errs)
          }
        _ =>
          Err([
            {
              pointer,
              code: "type.expected_object",
              message: "expected empty object",
            },
          ])
      }
    },
    encode_value: _ => Json::empty_object(),
    redact_value: _ => Json::empty_object(),
  }
}

///|
/// Typed field handle carrying a cached single-pass decoded value.
pub struct FieldKey[A] {
  priv name : String
  priv cached : A?
}

///|
priv struct RegisteredField[S] {
  name : String
  required : Bool
  schema_json : Json
  write_encode : (S, Map[String, Json]) -> Unit
  write_redact : (S, Map[String, Json]) -> Unit
}

///|
priv enum BuilderMode[S] {
  Collect(Array[RegisteredField[S]])
  Decode(Map[String, Json], String, Array[String], Array[FieldError])
}

///|
/// Builder passed into `object(...)` so `S` is inferred top-down for every
/// getter closure (`s => s.field`) and each field decodes exactly once per call.
pub struct ObjectBuilder[S] {
  priv mode : BuilderMode[S]
}

///|
pub fn[S, A] ObjectBuilder::req(
  self : ObjectBuilder[S],
  name : String,
  schema : Schema[A],
  get : (S) -> A,
  desc? : String,
  secret~ : Bool = false,
) -> FieldKey[A] {
  let effective = if secret { schema.secret() } else { schema }
  match self.mode {
    Collect(fields) => {
      let meta_json = merge_schema_meta(
        effective.json_schema_value,
        desc,
        secret,
        None,
      )
      fields.push({
        name,
        required: true,
        schema_json: meta_json,
        write_encode: fn(parent, out) {
          out[name] = (effective.encode_value)(get(parent))
        },
        write_redact: fn(parent, out) {
          out[name] = (effective.redact_value)(get(parent))
        },
      })
      { name, cached: None, }
    }
    Decode(obj, base_ptr, seen_keys, errs) => {
      seen_keys.push(name)
      let ptr = join_pointer(base_ptr, name)
      match obj.get(name) {
        None => {
          errs.push({
            pointer: ptr,
            code: "field.required",
            message: "missing required field '\{name}'",
          })
          { name, cached: None, }
        }
        Some(v) =>
          match (effective.decode_at)(v, ptr) {
            Ok(decoded) => { name, cached: Some(decoded), }
            Err(es) => {
              for e in es {
                errs.push(e)
              }
              { name, cached: None, }
            }
          }
      }
    }
  }
}

///|
/// Register a field with a default value when omitted or `null`.
/// Always encodes explicitly so `decode(encode(x)) == Ok(x)` round-trips cleanly.
pub fn[S, A] ObjectBuilder::req_default(
  self : ObjectBuilder[S],
  name : String,
  schema : Schema[A],
  default_val : A,
  get : (S) -> A,
  desc? : String,
  secret~ : Bool = false,
) -> FieldKey[A] {
  let effective = if secret { schema.secret() } else { schema }
  match self.mode {
    Collect(fields) => {
      let def_json = (effective.encode_value)(default_val)
      let meta_json = merge_schema_meta(
        effective.json_schema_value,
        desc,
        secret,
        Some(def_json),
      )
      fields.push({
        name,
        required: false,
        schema_json: meta_json,
        write_encode: fn(parent, out) {
          out[name] = (effective.encode_value)(get(parent))
        },
        write_redact: fn(parent, out) {
          out[name] = (effective.redact_value)(get(parent))
        },
      })
      { name, cached: None, }
    }
    Decode(obj, base_ptr, seen_keys, errs) => {
      seen_keys.push(name)
      let ptr = join_pointer(base_ptr, name)
      match obj.get(name) {
        None | Some(Null) => { name, cached: Some(default_val), }
        Some(v) =>
          match (effective.decode_at)(v, ptr) {
            Ok(decoded) => { name, cached: Some(decoded), }
            Err(es) => {
              for e in es {
                errs.push(e)
              }
              { name, cached: None, }
            }
          }
      }
    }
  }
}

///|
pub fn[S, A] ObjectBuilder::opt(
  self : ObjectBuilder[S],
  name : String,
  schema : Schema[A],
  get : (S) -> A?,
  desc? : String,
  secret~ : Bool = false,
) -> FieldKey[A?] {
  let effective = if secret { schema.secret() } else { schema }
  match self.mode {
    Collect(fields) => {
      let meta_json = merge_schema_meta(
        effective.json_schema_value,
        desc,
        secret,
        None,
      )
      fields.push({
        name,
        required: false,
        schema_json: meta_json,
        write_encode: fn(parent, out) {
          if get(parent) is Some(v) {
            out[name] = (effective.encode_value)(v)
          }
        },
        write_redact: fn(parent, out) {
          if get(parent) is Some(v) {
            out[name] = (effective.redact_value)(v)
          }
        },
      })
      { name, cached: None, }
    }
    Decode(obj, base_ptr, seen_keys, errs) => {
      seen_keys.push(name)
      let ptr = join_pointer(base_ptr, name)
      match obj.get(name) {
        None | Some(Null) => { name, cached: Some(None), }
        Some(v) =>
          match (effective.decode_at)(v, ptr) {
            Ok(decoded) => { name, cached: Some(Some(decoded)), }
            Err(es) => {
              for e in es {
                errs.push(e)
              }
              { name, cached: None, }
            }
          }
      }
    }
  }
}

///|
pub struct ObjectReader {
  priv base_ptr : String
}

///|
pub(all) suberror ReaderError {
  FieldDecodeFailed(Array[FieldError])
}

///|
/// Read a field's cached single-pass decoded value without re-running decoding or `refine`.
pub fn[A] ObjectReader::get(
  self : ObjectReader,
  key : FieldKey[A],
) -> A raise ReaderError {
  match key.cached {
    Some(v) => v
    None =>
      raise FieldDecodeFailed([
        {
          pointer: join_pointer(self.base_ptr, key.name),
          code: "schema.foreign_field_key",
          message: "field key '\{key.name}' was not decoded by this object builder",
        },
      ])
  }
}

///|
fn build_object_json_schema(
  entries : Array[(String, Bool, Json)],
  strict : Bool,
  desc : String?,
) -> Json {
  let props : Map[String, Json] = Map([])
  let required : Array[Json] = []
  for entry in entries {
    let (name, is_req, schema_json) = entry
    props[name] = schema_json
    if is_req {
      required.push(Json::string(name))
    }
  }
  let out : Map[String, Json] = Map([])
  out["type"] = Json::string("object")
  out["properties"] = Json::object(props)
  if required.length() > 0 {
    out["required"] = Json::array(required)
  }
  if strict {
    out["additionalProperties"] = Json::boolean(false)
  }
  if desc is Some(d) {
    out["description"] = Json::string(d)
  }
  Json::object(out)
}

///|
fn check_unknown_keys(
  obj : Map[String, Json],
  allowed : Array[String],
  base_ptr : String,
  errs : Array[FieldError],
) -> Unit {
  for k, _ in obj {
    if !allowed.contains(k) {
      errs.push({
        pointer: join_pointer(base_ptr, k),
        code: "field.unknown",
        message: "unexpected field '\{k}'",
      })
    }
  }
}

///|
/// Canonical bidirectional object schema constructor for any field count.
pub fn[S] object(
  spec : (ObjectBuilder[S]) -> (ObjectReader) -> S raise ReaderError,
  strict~ : Bool = true,
  desc? : String,
) -> Schema[S] {
  let collected : Array[RegisteredField[S]] = []
  let _ = spec({ mode: Collect(collected), })
  let entries = collected.map(f => (f.name, f.required, f.schema_json))
  let schema_json = build_object_json_schema(entries, strict, desc)
  {
    json_schema_value: schema_json,
    decode_at: fn(raw, pointer) {
      match raw {
        Object(obj) => {
          let seen_keys : Array[String] = []
          let errs : Array[FieldError] = []
          let build = spec({ mode: Decode(obj, pointer, seen_keys, errs), })
          if strict {
            check_unknown_keys(obj, seen_keys, pointer, errs)
          }
          if errs.length() > 0 {
            return Err(errs)
          }
          try build({ base_ptr: pointer, }) catch {
            FieldDecodeFailed(es) => Err(es)
          } noraise {
            v => Ok(v)
          }
        }
        _ =>
          Err([
            {
              pointer,
              code: "type.expected_object",
              message: "expected object",
            },
          ])
      }
    },
    encode_value: fn(s) {
      let out : Map[String, Json] = Map([])
      for f in collected {
        (f.write_encode)(s, out)
      }
      Json::object(out)
    },
    redact_value: fn(s) {
      let out : Map[String, Json] = Map([])
      for f in collected {
        (f.write_redact)(s, out)
      }
      Json::object(out)
    },
  }
}
