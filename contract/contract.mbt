///|
/// Side-effect classification of an operation (orthogonal to `idempotent`).
#derive(Debug, Eq)
pub(all) enum Effect {
  ReadOnly
  Mutating
  Destructive
}

///|
#derive(Debug, Eq)
pub(all) enum HttpMethod {
  Get
  Post
  Put
  Patch
  Delete
}

///|
#derive(Debug, Eq)
pub(all) struct HttpBind {
  verb : HttpMethod
  path : String
}

///|
#derive(Debug, Eq)
pub(all) struct McpBind {
  tool_name : String
}

///|
#derive(Debug, Eq)
pub(all) enum FaultCategory {
  Validation
  Unauthorized
  Forbidden
  NotFound
  Conflict
  RateLimited
  Transient
  Internal
}

///|
/// Unified structured error returned across HTTP, MCP, and future WebMCP surfaces.
#derive(Debug, Eq)
pub(all) struct Fault {
  code : String
  category : FaultCategory
  message : String
  pointer : String?
  retryable : Bool
  retry_after_ms : Int32?
  field_errors : Array[@schema.FieldError]
  hint : String?
  suggested_ops : Array[String]
}

///|
pub fn Fault::http_status(self : Fault) -> Int32 {
  match self.category {
    Validation => 422
    Unauthorized => 401
    Forbidden => 403
    NotFound => 404
    Conflict => 409
    RateLimited => 429
    Transient => 503
    Internal => 500
  }
}

///|
pub fn Fault::validation(
  field_errors : Array[@schema.FieldError],
  hint? : String,
) -> Fault {
  let first_ptr = if field_errors.length() > 0 {
    Some(field_errors[0].pointer)
  } else {
    None
  }
  {
    code: "input.invalid",
    category: Validation,
    message: "input validation failed",
    pointer: first_ptr,
    retryable: true,
    retry_after_ms: None,
    field_errors,
    hint: Some(
      hint.unwrap_or("Fix the reported JSON Pointer fields and retry."),
    ),
    suggested_ops: [],
  }
}

///|
pub fn Fault::unauthorized(message : String) -> Fault {
  {
    code: "auth.unauthorized",
    category: Unauthorized,
    message,
    pointer: None,
    retryable: false,
    retry_after_ms: None,
    field_errors: [],
    hint: Some("Supply valid credentials for this transport."),
    suggested_ops: [],
  }
}

///|
pub fn Fault::forbidden(message : String, required_scope? : String) -> Fault {
  let hint = match required_scope {
    Some(s) => "Caller lacks required scope '\{s}'."
    None => "Caller is not permitted to perform this operation."
  }
  {
    code: "auth.forbidden",
    category: Forbidden,
    message,
    pointer: None,
    retryable: false,
    retry_after_ms: None,
    field_errors: [],
    hint: Some(hint),
    suggested_ops: [],
  }
}

///|
pub fn Fault::conflict(
  code~ : String,
  message~ : String,
  pointer? : String,
  retryable~ : Bool = true,
  hint? : String,
  suggested_ops~ : Array[String] = [],
) -> Fault {
  {
    code,
    category: Conflict,
    message,
    pointer,
    retryable,
    retry_after_ms: None,
    field_errors: [],
    hint,
    suggested_ops,
  }
}

///|
pub fn Fault::not_found(
  code~ : String,
  message~ : String,
  pointer? : String,
  hint? : String,
  suggested_ops~ : Array[String] = [],
) -> Fault {
  {
    code,
    category: NotFound,
    message,
    pointer,
    retryable: false,
    retry_after_ms: None,
    field_errors: [],
    hint,
    suggested_ops,
  }
}

///|
pub fn Fault::to_json(self : Fault) -> Json {
  let out : Map[String, Json] = Map([])
  out["code"] = Json::string(self.code)
  out["status"] = Json::number(self.http_status().to_double())
  out["message"] = Json::string(self.message)
  out["retryable"] = Json::boolean(self.retryable)
  if self.pointer is Some(p) {
    out["pointer"] = Json::string(p)
  }
  if self.retry_after_ms is Some(ms) {
    out["retry_after_ms"] = Json::number(ms.to_double())
  }
  if self.hint is Some(h) {
    out["hint"] = Json::string(h)
  }
  if self.suggested_ops.length() > 0 {
    out["suggested_ops"] = Json::array(
      self.suggested_ops.map(op => Json::string(op)),
    )
  }
  if self.field_errors.length() > 0 {
    out["field_errors"] = Json::array(
      self.field_errors.map(fe => {
        let m : Map[String, Json] = Map([])
        m["pointer"] = Json::string(fe.pointer)
        m["code"] = Json::string(fe.code)
        m["message"] = Json::string(fe.message)
        Json::object(m)
      }),
    )
  }
  Json::object(out)
}

///|
/// Every domain `suberror` mapped into an `Op` implements `IntoFault` with an
/// exhaustive `match` so adding a new error variant breaks compilation until mapped.
pub(open) trait IntoFault {
  fn fault(Self) -> Fault
}

///|
/// Target-neutral operation specification (zero async/server-IO dependencies;
/// compiles identically on `native`, `js`, and `wasm-gc`).
pub struct OpSpec[I, O, E] {
  name : String
  toolset : String
  summary : String
  effect : Effect
  idempotent : Bool
  input : @schema.Schema[I]
  output : @schema.Schema[O]
  http : HttpBind?
  mcp : McpBind?
  input_samples : Array[I]
  output_samples : Array[O]
  error_samples : Array[E]
}

///|
pub fn[I, O, E] OpSpec::new(
  name~ : String,
  toolset~ : String = "default",
  summary~ : String,
  effect~ : Effect,
  idempotent~ : Bool = false,
  input~ : @schema.Schema[I],
  output~ : @schema.Schema[O],
  http? : HttpBind,
  mcp? : McpBind,
  input_samples~ : Array[I] = [],
  output_samples~ : Array[O] = [],
  error_samples~ : Array[E] = [],
) -> OpSpec[I, O, E] {
  {
    name,
    toolset,
    summary,
    effect,
    idempotent,
    input,
    output,
    http,
    mcp,
    input_samples,
    output_samples,
    error_samples,
  }
}
