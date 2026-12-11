///|
/// Single source of truth for operation visibility and auth requirements.
/// Drives `App::invoke`, `App::discover`, `App::list_toolsets`, OpenAPI `security`,
/// and MCP `tools/list` filtering.
#derive(Debug, Eq)
pub(all) enum Access {
  Public
  Authenticated(Array[String])
}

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
  Head
  Post
  Put
  Patch
  Delete
  Options
}

///|
/// Read-only HTTP binding descriptor (use `HttpBind::new` so future fields do
/// not break callers).
#derive(Debug, Eq)
pub struct HttpBind {
  verb : HttpMethod
  path : String
  success_status : Int32
}

///|
pub fn HttpBind::new(
  verb : HttpMethod,
  path : String,
  success_status~ : Int32 = 200,
) -> HttpBind {
  { verb, path, success_status, }
}

///|
/// Read-only MCP tool binding descriptor. When `tool_name` is omitted, it
/// defaults to `OpSpec.name`.
#derive(Debug, Eq)
pub struct McpBind {
  tool_name : String?
  title : String?
}

///|
pub fn McpBind::default(title? : String) -> McpBind {
  { tool_name: None, title, }
}

///|
pub fn McpBind::named(tool_name : String, title? : String) -> McpBind {
  { tool_name: Some(tool_name), title, }
}

///|
pub fn McpBind::resolved_name(self : McpBind, op_name : String) -> String {
  self.tool_name.unwrap_or(op_name)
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
/// Read-only structured error returned across HTTP, MCP, and future WebMCP
/// surfaces. Construct via category constructors so future fields stay non-breaking.
#derive(Debug, Eq)
pub struct Fault {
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
  code~ : String = "input.invalid",
  message~ : String = "input validation failed",
  hint? : String,
) -> Fault {
  let first_ptr = if field_errors.length() > 0 {
    Some(field_errors[0].pointer)
  } else {
    None
  }
  {
    code,
    category: Validation,
    message,
    pointer: first_ptr,
    retryable: false,
    retry_after_ms: None,
    field_errors,
    hint: Some(
      hint.unwrap_or("Fix the reported JSON Pointer fields and submit again."),
    ),
    suggested_ops: [],
  }
}

///|
pub fn Fault::unauthorized(
  message : String,
  code~ : String = "auth.unauthorized",
) -> Fault {
  {
    code,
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
pub fn Fault::forbidden(
  message : String,
  code~ : String = "auth.forbidden",
  required_scope? : String,
) -> Fault {
  let hint = match required_scope {
    Some(s) => "Caller lacks required scope '\{s}'."
    None => "Caller is not permitted to perform this operation."
  }
  {
    code,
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
  retryable~ : Bool = false,
  retry_after_ms? : Int32,
  hint? : String,
  suggested_ops~ : Array[String] = [],
) -> Fault {
  {
    code,
    category: Conflict,
    message,
    pointer,
    retryable,
    retry_after_ms,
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
pub fn Fault::rate_limited(
  message : String,
  retry_after_ms~ : Int32 = 1000,
  code~ : String = "rate.limited",
  hint? : String,
) -> Fault {
  {
    code,
    category: RateLimited,
    message,
    pointer: None,
    retryable: true,
    retry_after_ms: Some(retry_after_ms),
    field_errors: [],
    hint: Some(hint.unwrap_or("Wait for retry_after_ms and retry.")),
    suggested_ops: [],
  }
}

///|
pub fn Fault::transient(
  code~ : String,
  message~ : String,
  retry_after_ms~ : Int32 = 500,
  hint? : String,
) -> Fault {
  {
    code,
    category: Transient,
    message,
    pointer: None,
    retryable: true,
    retry_after_ms: Some(retry_after_ms),
    field_errors: [],
    hint: Some(hint.unwrap_or("Temporary failure; retry with backoff.")),
    suggested_ops: [],
  }
}

///|
pub fn Fault::internal(
  message : String,
  code~ : String = "internal.error",
  hint? : String,
) -> Fault {
  {
    code,
    category: Internal,
    message,
    pointer: None,
    retryable: false,
    retry_after_ms: None,
    field_errors: [],
    hint,
    suggested_ops: [],
  }
}

///|
/// Serialize as RFC 9457 Problem Details with structured agent-recovery extensions.
pub fn Fault::to_json(self : Fault) -> Json {
  let out : Map[String, Json] = Map([])
  out["type"] = Json::string("urn:webbit:fault:\{self.code}")
  out["title"] = Json::string(self.code)
  out["status"] = Json::number(self.http_status().to_double())
  out["detail"] = Json::string(self.message)
  out["code"] = Json::string(self.code)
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
/// Every domain `suberror` bound to an `Op` implements `IntoFault` exhaustively.
pub(open) trait IntoFault {
  fn fault(Self) -> Fault
}

///|
/// Target-neutral operation specification (zero async/server-IO dependencies).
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
