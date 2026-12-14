///|
/// A curried record constructor waiting for the remaining fields. Each `.req` /
/// `.opt` / `.req_default` call supplies one constructor parameter in order;
/// only a fully applied constructor (`RecordBuilder[Record, Record]`) finishes
/// the schema.
pub struct RecordBuilder[Record, Rest] {
  priv register : (ObjectBuilder[Record]) -> (ObjectReader) -> Rest raise ReaderError
}

///|
/// Describe a record in constructor order. For example, use
/// `record(id => count => Take::{ id, count, }, b => b.req(...).req(...))`.
/// The constructor runs only after all fields validate. Use `object` to
/// assemble by named field handles instead of position.
pub fn[Record, FirstField, Rest] record(
  make : (FirstField) -> Rest,
  fields : (RecordBuilder[Record, (FirstField) -> Rest]) -> RecordBuilder[
    Record,
    Record,
  ],
  strict~ : Bool = true,
  desc? : String,
) -> Schema[Record] {
  let plan = fields({ register: _ => _ => make, })
  object(plan.register, strict~, desc?)
}

///|
/// Register with the same object builder used by hand-written schemas.
/// Only the reader closure applies the constructor to decoded values.
fn[Record, Field, Rest] RecordBuilder::append(
  self : RecordBuilder[Record, (Field) -> Rest],
  register : (ObjectBuilder[Record]) -> FieldKey[Field],
) -> RecordBuilder[Record, Rest] {
  {
    register: b => {
      let read = (self.register)(b)
      let key = register(b)
      r => read(r)(r.get(key))
    },
  }
}

///|
/// Supply a required field to the next constructor parameter.
pub fn[Record, Field, Rest] RecordBuilder::req(
  self : RecordBuilder[Record, (Field) -> Rest],
  name : String,
  schema : Schema[Field],
  get : (Record) -> Field,
  desc? : String,
  secret~ : Bool = false,
) -> RecordBuilder[Record, Rest] {
  self.append(b => b.req(name, schema, get, desc?, secret~))
}

///|
/// Supply an optional field. An absent key yields `None`.
pub fn[Record, Field, Rest] RecordBuilder::opt(
  self : RecordBuilder[Record, (Field?) -> Rest],
  name : String,
  schema : Schema[Field],
  get : (Record) -> Field?,
  desc? : String,
  secret~ : Bool = false,
) -> RecordBuilder[Record, Rest] {
  self.append(b => b.opt(name, schema, get, desc?, secret~))
}

///|
/// Supply a field whose default is frozen at registration.
pub fn[Record, Field, Rest] RecordBuilder::req_default(
  self : RecordBuilder[Record, (Field) -> Rest],
  name : String,
  schema : Schema[Field],
  default_val : Field,
  get : (Record) -> Field,
  desc? : String,
  secret~ : Bool = false,
) -> RecordBuilder[Record, Rest] {
  self.append(b => b.req_default(name, schema, default_val, get, desc?, secret~))
}
