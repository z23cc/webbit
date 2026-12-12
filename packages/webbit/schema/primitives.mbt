///|
fn base_type_map(ty : String, desc : String?) -> Map[String, Json] {
  let obj : Map[String, Json] = Map([])
  obj["type"] = Json::string(ty)
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  obj
}

///|
/// Bidirectional UTF-8 string schema with optional Unicode char-length bounds
/// and leading/trailing whitespace trimming (`trim=true`).
pub fn string(
  min_len? : Int32,
  max_len? : Int32,
  trim~ : Bool = false,
  desc? : String,
) -> Schema[String] {
  let obj = base_type_map("string", desc)
  if min_len is Some(n) {
    obj["minLength"] = Json::number(n.to_double())
  }
  if max_len is Some(n) {
    obj["maxLength"] = Json::number(n.to_double())
  }
  {
    declaration: Lazy::ready({ json: Json::object(obj), errors: [], }),
    fill_defaults: None,
    decode_at: fn(raw, pointer) {
      guard raw is String(s) else {
        return Err(
          field_err(pointer, "type.expected_string", "expected string"),
        )
      }
      let val = if trim { s.trim().to_owned() } else { s }
      let len = val.char_length()
      if min_len is Some(min) && len < min {
        return Err(
          field_err(
            pointer,
            "string.min_length",
            "must be at least \{min} characters",
          ),
        )
      }
      if max_len is Some(max) && len > max {
        return Err(
          field_err(
            pointer,
            "string.max_length",
            "must be at most \{max} characters",
          ),
        )
      }
      Ok(val)
    },
    encode_value: s => Json::string(s),
    redact_value: s => Json::string(s),
  }
}

///|
/// Bidirectional exact signed 32-bit integer schema rejecting fractional,
/// non-finite, or out-of-range JSON numbers.
pub fn int(min? : Int32, max? : Int32, desc? : String) -> Schema[Int32] {
  let obj = base_type_map("integer", desc)
  if min is Some(n) {
    obj["minimum"] = Json::number(n.to_double())
  }
  if max is Some(n) {
    obj["maximum"] = Json::number(n.to_double())
  }
  {
    declaration: Lazy::ready({ json: Json::object(obj), errors: [], }),
    fill_defaults: None,
    decode_at: fn(raw, pointer) {
      guard raw is Number(n, ..) else {
        return Err(
          field_err(pointer, "type.expected_integer", "expected integer"),
        )
      }
      if n.is_nan() || n.is_inf() {
        return Err(
          field_err(pointer, "type.expected_integer", "expected integer"),
        )
      }
      let i = n.to_int()
      if i.to_double() != n {
        return Err(
          field_err(pointer, "type.expected_integer", "expected integer"),
        )
      }
      if min is Some(lo) && i < lo {
        return Err(field_err(pointer, "number.min", "must be >= \{lo}"))
      }
      if max is Some(hi) && i > hi {
        return Err(field_err(pointer, "number.max", "must be <= \{hi}"))
      }
      Ok(i)
    },
    encode_value: i => Json::number(i.to_double()),
    redact_value: i => Json::number(i.to_double()),
  }
}

///|
/// Bidirectional finite IEEE-754 double schema with optional inclusive bounds.
pub fn double(min? : Double, max? : Double, desc? : String) -> Schema[Double] {
  let obj = base_type_map("number", desc)
  if min is Some(n) {
    obj["minimum"] = Json::number(n)
  }
  if max is Some(n) {
    obj["maximum"] = Json::number(n)
  }
  {
    declaration: Lazy::ready({ json: Json::object(obj), errors: [], }),
    fill_defaults: None,
    decode_at: fn(raw, pointer) {
      guard raw is Number(n, ..) else {
        return Err(
          field_err(pointer, "type.expected_number", "expected number"),
        )
      }
      if n.is_nan() || n.is_inf() {
        return Err(
          field_err(pointer, "number.not_finite", "expected finite number"),
        )
      }
      if min is Some(lo) && n < lo {
        return Err(field_err(pointer, "number.min", "must be >= \{lo}"))
      }
      if max is Some(hi) && n > hi {
        return Err(field_err(pointer, "number.max", "must be <= \{hi}"))
      }
      Ok(n)
    },
    encode_value: n => Json::number(n),
    redact_value: n => Json::number(n),
  }
}

///|
/// Bidirectional JSON boolean schema.
pub fn boolean(desc? : String) -> Schema[Bool] {
  let obj = base_type_map("boolean", desc)
  {
    declaration: Lazy::ready({ json: Json::object(obj), errors: [], }),
    fill_defaults: None,
    decode_at: fn(raw, pointer) {
      match raw {
        True => Ok(true)
        False => Ok(false)
        _ =>
          Err(field_err(pointer, "type.expected_boolean", "expected boolean"))
      }
    },
    encode_value: b => Json::boolean(b),
    redact_value: b => Json::boolean(b),
  }
}

///|
/// Closed string-backed enum. Payloads must round-trip through their JSON
/// codecs so mutable variants can be reconstructed independently on each read.
pub fn[T : Eq + ToJson + @json.FromJson] enum_str(
  variants : Array[(String, T)],
  desc? : String,
) -> Schema[T] {
  let obj = base_type_map("string", desc)
  let keys = variants.map(pair => pair.0)
  obj["enum"] = Json::array(keys.map(k => Json::string(k)))
  let restore = fn(snapshot : Json) -> T? {
    try @json.from_json(copy_json(snapshot)) catch {
      _ => None
    } noraise {
      v => Some(v)
    }
  }
  let entries = variants.map(pair => {
    let snapshot = copy_json(ToJson::to_json(pair.1))
    let frozen = restore(snapshot)
    (pair.0, snapshot, if frozen == Some(pair.1) { frozen } else { None })
  })
  let encode_fn = fn(val : T) -> Json {
    for (key, _, frozen) in entries {
      if frozen == Some(val) {
        return Json::string(key)
      }
    }
    // An invalid enum must remain invalid even inside nullable(enum_str(...)).
    Json::object(Map([]))
  }
  {
    declaration: Lazy::ready({ json: Json::object(obj), errors: [], }),
    fill_defaults: None,
    decode_at: fn(raw, pointer) {
      guard raw is String(s) else {
        return Err(
          field_err(pointer, "type.expected_string", "expected enum string"),
        )
      }
      for (key, snapshot, frozen) in entries {
        if key == s {
          if frozen is Some(_) && restore(snapshot) is Some(value) {
            return Ok(value)
          }
          return Err(field_err(pointer, "enum.invalid", "invalid enum payload"))
        }
      }
      let allowed = keys.join(", ")
      Err(field_err(pointer, "enum.invalid", "must be one of: \{allowed}"))
    },
    encode_value: encode_fn,
    redact_value: encode_fn,
  }
}

///|
/// Nullable schema allowing explicit JSON `null` (`None`) or a valid `T` (`Some(v)`).
pub fn[T] nullable(inner : Schema[T], desc? : String) -> Schema[T?] {
  let obj : Map[String, Json] = Map([])
  let null_schema = base_type_map("null", None)
  if desc is Some(d) {
    obj["description"] = Json::string(d)
  }
  {
    declaration: inner.map_description(json => {
      obj["anyOf"] = Json::array([json, Json::object(null_schema)])
      Json::object(obj)
    }),
    fill_defaults: inner.fill_defaults,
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
/// Bidirectional homogeneous JSON array schema with optional item count bounds
/// and indexed RFC 6901 error pointers (`/field/0`, ...).
pub fn[T] array(
  item : Schema[T],
  min_items? : Int32,
  max_items? : Int32,
  desc? : String,
) -> Schema[Array[T]] {
  let obj = base_type_map("array", desc)
  if min_items is Some(n) {
    obj["minItems"] = Json::number(n.to_double())
  }
  if max_items is Some(n) {
    obj["maxItems"] = Json::number(n.to_double())
  }
  {
    declaration: item.map_description(json => {
      obj["items"] = json
      Json::object(obj)
    }),
    fill_defaults: item.fill_defaults.map(fill => {
      fn(raw) {
        guard raw is Array(items) else { return raw }
        Json::array(items.map(fill))
      }
    }),
    decode_at: fn(raw, pointer) {
      guard raw is Array(xs) else {
        return Err(field_err(pointer, "type.expected_array", "expected array"))
      }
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
  let obj = base_type_map("object", desc)
  if min_keys is Some(n) {
    obj["minProperties"] = Json::number(n.to_double())
  }
  if max_keys is Some(n) {
    obj["maxProperties"] = Json::number(n.to_double())
  }
  {
    declaration: value.map_description(json => {
      obj["additionalProperties"] = json
      Json::object(obj)
    }),
    fill_defaults: value.fill_defaults.map(fill => {
      fn(raw) {
        guard raw is Object(entries) else { return raw }
        let out : Map[String, Json] = Map([])
        for k, v in entries {
          out[k] = fill(v)
        }
        Json::object(out)
      }
    }),
    decode_at: fn(raw, pointer) {
      guard raw is Object(m) else {
        return Err(
          field_err(pointer, "type.expected_object", "expected object map"),
        )
      }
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
  let obj = base_type_map("object", desc)
  obj["properties"] = Json::empty_object()
  obj["additionalProperties"] = Json::boolean(false)
  {
    declaration: Lazy::ready({ json: Json::object(obj), errors: [], }),
    fill_defaults: None,
    decode_at: fn(raw, pointer) {
      guard raw is Object(m) else {
        return Err(
          field_err(pointer, "type.expected_object", "expected empty object"),
        )
      }
      if m.length() == 0 {
        return Ok(())
      }
      let errs : Array[FieldError] = []
      for k, _ in m {
        errs.push({
          pointer: join_pointer(pointer, k),
          code: "field.unknown",
          message: "unexpected field '\{k}'",
        })
      }
      Err(errs)
    },
    encode_value: _ => Json::empty_object(),
    redact_value: _ => Json::empty_object(),
  }
}
