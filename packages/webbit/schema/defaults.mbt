///|
fn copy_json(value : Json) -> Json {
  value.transform(Replacer((_, v) => Some(v)))
}

///|
/// An inline child schema is re-created as the reader runs. Fill from the
/// original registration before entering any of those readers.
fn[S] object_defaults(fields : Array[RegisteredField[S]]) -> ((Json) -> Json)? {
  let affected = fields.filter(f => {
    f.snapshot is Some(_) || f.fill_defaults is Some(_)
  })
  guard !affected.is_empty() else { return None }
  Some(fn(raw) {
    guard raw is Object(obj) else { return raw }
    let out = obj.copy()
    for field in affected {
      let value = match obj.get(field.name) {
        Some(v) => v
        None =>
          match field.snapshot {
            Some(snapshot) => copy_json(snapshot)
            None => continue
          }
      }
      out[field.name] = match field.fill_defaults {
        Some(fill) => fill(value)
        None => value
      }
    }
    Json::object(out)
  })
}

///|
/// Keep declaration checks lazy. Rebuilding an inline child while reading its
/// parent must not evaluate predicates for that child's defaults a second time.
priv struct Declaration {
  json : Json
  errors : Array[(String, String)]
  // A partially filled form cannot decode the entire object. Keep its field
  // codecs with the declaration so transformations such as trim are visible.
  recode_fields : Map[String, (Json) -> Json?]?
}

///|
fn[T] Schema::map_description(
  self : Schema[T],
  wrap : (Json) -> Json,
) -> Lazy[Declaration] {
  Lazy(() => {
    let child = self.declaration.force()
    { ..child, json: wrap(child.json), }
  })
}

///|
fn[T] Schema::declare_field(
  self : Schema[T],
  desc : String?,
  snapshot : Json?,
) -> Declaration {
  let child = self.declaration.force()
  let errors = child.errors.copy()
  let mut published = None
  if snapshot is Some(value) {
    match self.decode(value) {
      Ok(normalized) =>
        if !self.contains_secret() {
          published = Some(self.encode(normalized))
        }
      Err(es) =>
        for e in es {
          // Only report the declaration site. Dynamic map keys and predicate
          // messages can contain private input.
          errors.push(("", e.code))
        }
    }
  }
  {
    ..child,
    json: merge_schema_meta(child.json, desc, false, published),
    errors,
  }
}

///|
/// Invalid defaults as (declaration pointer, constraint code) pairs, without values.
pub fn[T] Schema::default_errors(self : Schema[T]) -> Array[(String, String)] {
  self.declaration.force().errors.copy()
}
