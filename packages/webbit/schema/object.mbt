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
  field_declaration : () -> Declaration
  recode : (Json) -> Json?
  snapshot : Json?
  fill_defaults : ((Json) -> Json)?
  write_encode : (S, Map[String, Json]) -> Unit
  write_redact : (S, Map[String, Json]) -> Unit
}

///|
priv enum BuilderMode[S] {
  Collect(Array[RegisteredField[S]])
  Decode(Map[String, Json], String, Set[String], Array[FieldError])
}

///|
/// Builder passed into `object(...)` so `S` is inferred top-down for every
/// getter closure (`s => s.field`) and each field decodes exactly once per call.
pub struct ObjectBuilder[S] {
  priv mode : BuilderMode[S]
}

///|
/// Declare a required object property backed by `schema` and getter `get`.
/// Set `secret=true` to mark `"writeOnly": true` and redact values in traces.
pub fn[S, A] ObjectBuilder::req(
  self : ObjectBuilder[S],
  name : String,
  schema : Schema[A],
  get : (S) -> A,
  desc? : String,
  secret~ : Bool = false,
) -> FieldKey[A] {
  self.required_field(name, schema, None, get, desc, secret)
}

///|
/// Freeze the encoded default at declaration. On an absent key each request
/// decodes an independent copy with the same constraints as explicit input.
/// Explicit JSON `null` is validated by `schema` (use `nullable(...)` to accept
/// `null`). Secret fields omit `"default"` from JSON Schema to avoid leaking secrets.
pub fn[S, A] ObjectBuilder::req_default(
  self : ObjectBuilder[S],
  name : String,
  schema : Schema[A],
  default_val : A,
  get : (S) -> A,
  desc? : String,
  secret~ : Bool = false,
) -> FieldKey[A] {
  self.required_field(name, schema, Some(default_val), get, desc, secret)
}

///|
/// Defaults have already been materialized at the root. Both kinds of field
/// now take the same decode path, including explicit null and error pointers.
fn[S, A] ObjectBuilder::required_field(
  self : ObjectBuilder[S],
  name : String,
  schema : Schema[A],
  default_val : A?,
  get : (S) -> A,
  desc : String?,
  secret : Bool,
) -> FieldKey[A] {
  match self.mode {
    Collect(fields) => {
      let effective = if secret { schema.secret() } else { schema }
      let snapshot = default_val.map(v => copy_json(effective.encode(v)))
      fields.push({
        name,
        required: snapshot is None,
        field_declaration: () => effective.declare_field(desc, snapshot),
        snapshot,
        fill_defaults: effective.fill_defaults,
        recode: raw => effective.recode(raw),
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
      seen_keys.insert(name)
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
          match (schema.decode_at)(v, ptr) {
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
/// Register an optional field (`A?`). Absent key decodes to `None` and `None`
/// is omitted on encode. Explicit JSON `null` is delegated to `schema` so
/// `opt("k", nullable(T), ...)` preserves tri-state PATCH semantics cleanly.
pub fn[S, A] ObjectBuilder::opt(
  self : ObjectBuilder[S],
  name : String,
  schema : Schema[A],
  get : (S) -> A?,
  desc? : String,
  secret~ : Bool = false,
) -> FieldKey[A?] {
  match self.mode {
    Collect(fields) => {
      let effective = if secret { schema.secret() } else { schema }
      fields.push({
        name,
        required: false,
        field_declaration: () => effective.declare_field(desc, None),
        snapshot: None,
        fill_defaults: effective.fill_defaults,
        recode: raw => effective.recode(raw),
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
      seen_keys.insert(name)
      let ptr = join_pointer(base_ptr, name)
      match obj.get(name) {
        None => { name, cached: Some(None), }
        Some(v) =>
          match (schema.decode_at)(v, ptr) {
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
/// Single-pass reader passed to an `object(...)` constructor closure to fetch
/// each field's cached decoded value via `r.get(key)`.
pub struct ObjectReader {
  priv base_ptr : String
}

///|
/// Error raised by `ObjectReader::get` when a required field failed decoding.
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
      raise FieldDecodeFailed(
        field_err(
          join_pointer(self.base_ptr, key.name),
          "schema.foreign_field_key",
          "field key '\{key.name}' was not decoded by this object builder",
        ),
      )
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
  let seen_req : Set[String] = Set([])
  for entry in entries {
    let (name, is_req, schema_json) = entry
    props[name] = schema_json
    if is_req && seen_req.insert_and_check(name) {
      required.push(Json::string(name))
    }
  }
  let out = base_type_map("object", desc)
  out["properties"] = Json::object(props)
  if required.length() > 0 {
    out["required"] = Json::array(required)
  }
  if strict {
    out["additionalProperties"] = Json::boolean(false)
  }
  Json::object(out)
}

///|
fn check_unknown_keys(
  obj : Map[String, Json],
  allowed : Set[String],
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
fn[A] Schema::recode(self : Schema[A], raw : Json) -> Json? {
  match self.decode(raw) {
    Ok(value) => Some(self.encode(value))
    Err(_) => None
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
  {
    declaration: Lazy(() => {
      let errors : Array[(String, String)] = []
      let codecs = Map([])
      let entries = collected.map(f => {
        codecs[f.name] = f.recode
        let field = (f.field_declaration)()
        for err in field.errors {
          errors.push((join_pointer("", f.name) + err.0, err.1))
        }
        (f.name, f.required, field.json)
      })
      {
        json: build_object_json_schema(entries, strict, desc),
        errors,
        recode_fields: Some(codecs),
      }
    }),
    fill_defaults: object_defaults(collected),
    decode_at: fn(raw, pointer) {
      guard raw is Object(obj) else {
        return Err(
          field_err(pointer, "type.expected_object", "expected object"),
        )
      }
      let seen_keys : Set[String] = Set([])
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
