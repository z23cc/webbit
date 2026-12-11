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
/// A bidirectional, macro-less schema witness for type `T`.
/// One value produces Draft 2020-12 JSON Schema, multi-error decoding with
/// RFC 6901 JSON Pointers, wire encoding, and secret-safe trace redaction.
pub struct Schema[T] {
  priv json_schema_value : Json
  priv decode_at : (Json, String) -> Result[T, Array[FieldError]]
  priv encode_value : (T) -> Json
  priv redact_value : (T) -> Json
}

///|
/// Return the Draft 2020-12 JSON Schema describing `T`.
pub fn[T] Schema::json_schema(self : Schema[T]) -> Json {
  self.json_schema_value
}

///|
/// Decode and validate a JSON value into `T`, accumulating all field errors.
pub fn[T] Schema::decode(
  self : Schema[T],
  raw : Json,
) -> Result[T, Array[FieldError]] {
  (self.decode_at)(raw, "")
}

///|
/// Encode `T` into JSON using the exact same field names and codecs as decoding.
pub fn[T] Schema::encode(self : Schema[T], value : T) -> Json {
  (self.encode_value)(value)
}

///|
/// Encode `T` into a trace-safe JSON representation where secret fields are
/// replaced with `"[REDACTED]"`.
pub fn[T] Schema::redact(self : Schema[T], value : T) -> Json {
  (self.redact_value)(value)
}

///|
/// Asymmetric input-only schema view for operations that do not encode inputs.
pub struct InputSchema[I] {
  priv json_schema_value : Json
  priv decode_at : (Json, String) -> Result[I, Array[FieldError]]
}

///|
pub fn[I] InputSchema::json_schema(self : InputSchema[I]) -> Json {
  self.json_schema_value
}

///|
pub fn[I] InputSchema::decode(
  self : InputSchema[I],
  raw : Json,
) -> Result[I, Array[FieldError]] {
  (self.decode_at)(raw, "")
}

///|
/// Asymmetric output-only schema view for server-computed projections.
pub struct OutputSchema[O] {
  priv json_schema_value : Json
  priv encode_value : (O) -> Json
  priv redact_value : (O) -> Json
}

///|
pub fn[O] OutputSchema::json_schema(self : OutputSchema[O]) -> Json {
  self.json_schema_value
}

///|
pub fn[O] OutputSchema::encode(self : OutputSchema[O], value : O) -> Json {
  (self.encode_value)(value)
}

///|
pub fn[O] OutputSchema::redact(self : OutputSchema[O], value : O) -> Json {
  (self.redact_value)(value)
}

///|
pub fn[T] Schema::as_input(self : Schema[T]) -> InputSchema[T] {
  { json_schema_value: self.json_schema_value, decode_at: self.decode_at, }
}

///|
pub fn[T] Schema::as_output(self : Schema[T]) -> OutputSchema[T] {
  {
    json_schema_value: self.json_schema_value,
    encode_value: self.encode_value,
    redact_value: self.redact_value,
  }
}

///|
fn merge_schema_meta(base : Json, desc : String?, write_only : Bool) -> Json {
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
      Json::object(out)
    }
    other => other
  }
}

///|
/// Attach a human/agent description to any schema.
pub fn[T] Schema::describe(self : Schema[T], description : String) -> Schema[T] {
  {
    json_schema_value: merge_schema_meta(
      self.json_schema_value,
      Some(description),
      false,
    ),
    decode_at: self.decode_at,
    encode_value: self.encode_value,
    redact_value: self.redact_value,
  }
}

///|
/// Mark a schema as secret so `redact` replaces its value with `"[REDACTED]"`
/// and JSON Schema emits `"writeOnly": true`.
pub fn[T] Schema::secret(self : Schema[T]) -> Schema[T] {
  {
    json_schema_value: merge_schema_meta(self.json_schema_value, None, true),
    decode_at: self.decode_at,
    encode_value: self.encode_value,
    redact_value: _ => Json::string("[REDACTED]"),
  }
}

///|
/// Add a domain refinement check while preserving JSON Schema and encoding.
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
/// String schema with optional `min_len`, `max_len`, and `trim` constraints.
/// Constraints are enforced in both JSON Schema and decoding from one declaration.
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
/// Integer schema with optional `min` and `max` bounds.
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
/// Boolean schema.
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
/// Array schema that accumulates item errors with indexed JSON Pointers (`/0`, `/1`).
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
/// Typed field handle returned by `ObjectBuilder::req` / `ObjectBuilder::opt`.
pub struct FieldKey[A] {
  priv decode_from_map : (Map[String, Json], String) -> Result[
    A,
    Array[FieldError],
  ]
}

///|
priv struct RegisteredField[S] {
  name : String
  required : Bool
  schema_json : Json
  check : (Map[String, Json], String, Array[FieldError]) -> Unit
  write_encode : (S, Map[String, Json]) -> Unit
  write_redact : (S, Map[String, Json]) -> Unit
}

///|
/// Builder passed into `object(...)` so `S` is inferred top-down for every
/// getter closure (`s => s.field`) with zero type annotations and no arity cap.
pub struct ObjectBuilder[S] {
  priv fields : Array[RegisteredField[S]]
}

///|
/// Register a required field once for JSON Schema, decoding, encoding, and redaction.
pub fn[S, A] ObjectBuilder::req(
  self : ObjectBuilder[S],
  name : String,
  schema : Schema[A],
  get : (S) -> A,
  desc? : String,
  secret~ : Bool = false,
) -> FieldKey[A] {
  let effective = if secret { schema.secret() } else { schema }
  let meta_json = merge_schema_meta(effective.json_schema_value, desc, secret)
  let decode_from_map = fn(
    obj : Map[String, Json],
    base_ptr : String,
  ) -> Result[A, Array[FieldError]] {
    let ptr = join_pointer(base_ptr, name)
    match obj.get(name) {
      None =>
        Err([
          {
            pointer: ptr,
            code: "field.required",
            message: "missing required field '\{name}'",
          },
        ])
      Some(v) => (effective.decode_at)(v, ptr)
    }
  }
  self.fields.push({
    name,
    required: true,
    schema_json: meta_json,
    check: fn(obj, base_ptr, errs) {
      if decode_from_map(obj, base_ptr) is Err(es) {
        for e in es {
          errs.push(e)
        }
      }
    },
    write_encode: fn(parent, out) {
      out[name] = (effective.encode_value)(get(parent))
    },
    write_redact: fn(parent, out) {
      out[name] = (effective.redact_value)(get(parent))
    },
  })
  { decode_from_map, }
}

///|
/// Register an optional field (`A?`). Omitted or `null` decodes to `None`;
/// `None` is omitted on encode.
pub fn[S, A] ObjectBuilder::opt(
  self : ObjectBuilder[S],
  name : String,
  schema : Schema[A],
  get : (S) -> A?,
  desc? : String,
  secret~ : Bool = false,
) -> FieldKey[A?] {
  let effective = if secret { schema.secret() } else { schema }
  let meta_json = merge_schema_meta(effective.json_schema_value, desc, secret)
  let decode_from_map = fn(
    obj : Map[String, Json],
    base_ptr : String,
  ) -> Result[A?, Array[FieldError]] {
    let ptr = join_pointer(base_ptr, name)
    match obj.get(name) {
      None | Some(Null) => Ok(None)
      Some(v) =>
        match (effective.decode_at)(v, ptr) {
          Ok(decoded) => Ok(Some(decoded))
          Err(es) => Err(es)
        }
    }
  }
  self.fields.push({
    name,
    required: false,
    schema_json: meta_json,
    check: fn(obj, base_ptr, errs) {
      if decode_from_map(obj, base_ptr) is Err(es) {
        for e in es {
          errs.push(e)
        }
      }
    },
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
  { decode_from_map, }
}

///|
/// Checked reader passed to the object constructor after every registered field passes validation.
pub struct ObjectReader {
  priv raw : Map[String, Json]
  priv base_ptr : String
}

///|
pub(all) suberror ReaderError {
  FieldDecodeFailed(Array[FieldError])
}

///|
pub fn[A] ObjectReader::get(
  self : ObjectReader,
  key : FieldKey[A],
) -> A raise ReaderError {
  match (key.decode_from_map)(self.raw, self.base_ptr) {
    Ok(v) => v
    Err(es) => raise FieldDecodeFailed(es)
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
/// Canonical object schema constructor for any number of fields.
/// Returns a bidirectional `Schema[S]` with single-source JSON Schema, decoding,
/// encoding, and secret redaction.
pub fn[S] object(
  spec : (ObjectBuilder[S]) -> (ObjectReader) -> S raise ReaderError,
  strict~ : Bool = true,
  desc? : String,
) -> Schema[S] {
  let builder : ObjectBuilder[S] = { fields: [], }
  let build = spec(builder)
  let fields = builder.fields
  let entries = fields.map(f => (f.name, f.required, f.schema_json))
  let allowed = fields.map(f => f.name)
  let schema_json = build_object_json_schema(entries, strict, desc)
  {
    json_schema_value: schema_json,
    decode_at: fn(raw, pointer) {
      match raw {
        Object(obj) => {
          let errs : Array[FieldError] = []
          if strict {
            check_unknown_keys(obj, allowed, pointer, errs)
          }
          for f in fields {
            (f.check)(obj, pointer, errs)
          }
          if errs.length() > 0 {
            return Err(errs)
          }
          try build({ raw: obj, base_ptr: pointer, }) catch {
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
      for f in fields {
        (f.write_encode)(s, out)
      }
      Json::object(out)
    },
    redact_value: fn(s) {
      let out : Map[String, Json] = Map([])
      for f in fields {
        (f.write_redact)(s, out)
      }
      Json::object(out)
    },
  }
}
