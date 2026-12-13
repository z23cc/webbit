///|
/// A record constructor waiting for the remaining fields. Each field consumes
/// one parameter. Only a completed constructor can finish a record schema.
pub struct RecordBuilder[S, Next] {
  priv register : (ObjectBuilder[S]) -> (ObjectReader) -> Next raise ReaderError
}

///|
/// Describe a record in constructor order. For example, use
/// `record(id => count => Take::{ id, count, }, b => b.req(...).req(...))`.
/// The constructor runs only after all fields validate. Use `object` to
/// assemble by named field handles instead of position.
pub fn[S, A, Next] record(
  make : (A) -> Next,
  fields : (RecordBuilder[S, (A) -> Next]) -> RecordBuilder[S, S],
  strict~ : Bool = true,
  desc? : String,
) -> Schema[S] {
  let plan = fields({ register: _ => _ => make, })
  object(plan.register, strict~, desc?)
}

///|
/// Register with the same object builder used by hand-written schemas.
/// Only the reader closure applies the constructor to decoded values.
fn[S, A, Next] RecordBuilder::append(
  self : RecordBuilder[S, (A) -> Next],
  register : (ObjectBuilder[S]) -> FieldKey[A],
) -> RecordBuilder[S, Next] {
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
pub fn[S, A, Next] RecordBuilder::req(
  self : RecordBuilder[S, (A) -> Next],
  name : String,
  schema : Schema[A],
  get : (S) -> A,
  desc? : String,
  secret~ : Bool = false,
) -> RecordBuilder[S, Next] {
  self.append(b => b.req(name, schema, get, desc?, secret~))
}

///|
/// Supply an optional field. An absent key yields `None`.
pub fn[S, A, Next] RecordBuilder::opt(
  self : RecordBuilder[S, (A?) -> Next],
  name : String,
  schema : Schema[A],
  get : (S) -> A?,
  desc? : String,
  secret~ : Bool = false,
) -> RecordBuilder[S, Next] {
  self.append(b => b.opt(name, schema, get, desc?, secret~))
}

///|
/// Supply a field whose default is frozen at registration.
pub fn[S, A, Next] RecordBuilder::req_default(
  self : RecordBuilder[S, (A) -> Next],
  name : String,
  schema : Schema[A],
  default_val : A,
  get : (S) -> A,
  desc? : String,
  secret~ : Bool = false,
) -> RecordBuilder[S, Next] {
  self.append(b => b.req_default(name, schema, default_val, get, desc?, secret~))
}
