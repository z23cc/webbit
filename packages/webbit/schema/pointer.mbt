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
fn field_err(
  pointer : String,
  code : String,
  message : String,
) -> Array[FieldError] {
  [{ pointer, code, message, }]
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
