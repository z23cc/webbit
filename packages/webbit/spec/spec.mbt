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
/// Whether a write accepts unkeyed calls. Independent of the semantic
/// idempotence of the operation itself. Reads ignore optional keys.
#derive(Debug, Eq)
pub(all) enum ReplayPolicy {
  Optional
  Required
}

///|
/// Standard HTTP/1.1 request methods supported by `webbit` routing and discovery.
#derive(Debug, Eq, Hash)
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
/// Return `true` for RFC 9110 safe methods (`GET`, `HEAD`, `OPTIONS`).
pub fn HttpMethod::is_safe(self : HttpMethod) -> Bool {
  match self {
    Get | Head | Options => true
    Post | Put | Patch | Delete => false
  }
}

///|
/// Format the HTTP method as its canonical uppercase wire token (e.g. `"POST"`).
pub fn HttpMethod::as_str(self : HttpMethod) -> String {
  match self {
    Get => "GET"
    Head => "HEAD"
    Post => "POST"
    Put => "PUT"
    Patch => "PATCH"
    Delete => "DELETE"
    Options => "OPTIONS"
  }
}

///|
/// Canonical validated route path segment shared by `core::verify`, `http::Router`,
/// and OpenAPI discovery so verification and dispatch can never disagree.
#derive(Debug, Eq)
pub(all) enum RouteSegment {
  Static(String)
  Param(String)
}

///|
fn is_safe_static_segment_char(ch : Char) -> Bool {
  (ch >= 'A' && ch <= 'Z') ||
  (ch >= 'a' && ch <= 'z') ||
  (ch >= '0' && ch <= '9') ||
  ch == '-' ||
  ch == '.' ||
  ch == '_' ||
  ch == '~' ||
  ch == '!' ||
  ch == '$' ||
  ch == '&' ||
  ch == '\'' ||
  ch == '(' ||
  ch == ')' ||
  ch == '*' ||
  ch == '+' ||
  ch == ',' ||
  ch == ';' ||
  ch == '=' ||
  ch == ':' ||
  ch == '@'
}

///|
fn is_safe_param_name_char(ch : Char) -> Bool {
  (ch >= 'A' && ch <= 'Z') ||
  (ch >= 'a' && ch <= 'z') ||
  (ch >= '0' && ch <= '9') ||
  ch == '_' ||
  ch == '-'
}

///|
/// Parse and validate a route template (must start with `/`, no trailing slash
/// except `/`, no empty `//` segments, whole-segment `{param}` using
/// `[A-Za-z0-9_-]+` with no repeats, and static segments restricted to
/// unescaped RFC 3986 path chars without `%`, `#`, `?`, or whitespace).
pub fn parse_route_path(path : String) -> Result[Array[RouteSegment], String] {
  if path == "" || !path.has_prefix("/") {
    return Err("route path '\{path}' must start with '/'")
  }
  if path == "/" {
    return Ok([])
  }
  if path.has_suffix("/") {
    return Err("route path '\{path}' must not have a trailing slash")
  }
  let segments : Array[RouteSegment] = []
  let seen_params : Set[String] = Set([])
  let mut first = true
  for part in path.split("/") {
    if first {
      first = false
      continue
    }
    let seg = part.to_owned()
    if seg == "" {
      return Err("route path '\{path}' contains an empty segment")
    }
    let chars = seg.to_array()
    let has_open = seg.contains("{")
    let has_close = seg.contains("}")
    if has_open || has_close {
      if chars.length() < 3 ||
        chars[0] != '{' ||
        chars[chars.length() - 1] != '}' {
        return Err(
          "route path '\{path}' segment '\{seg}' must be a whole-segment '{param}'",
        )
      }
      let buf = StringBuilder()
      for i = 1; i < chars.length() - 1; i = i + 1 {
        let ch = chars[i]
        if !is_safe_param_name_char(ch) {
          return Err(
            "route path '\{path}' parameter segment '\{seg}' contains invalid character",
          )
        }
        buf.write_char(ch)
      }
      let name = buf.to_string()
      if !seen_params.insert_and_check(name) {
        return Err("route path '\{path}' repeats parameter '{\{name}}'")
      }
      segments.push(Param(name))
    } else {
      if seg == "." || seg == ".." {
        return Err("route path '\{path}' must not contain dot segment '\{seg}'")
      }
      for ch in seg {
        if !is_safe_static_segment_char(ch) {
          return Err(
            "route path '\{path}' static segment '\{seg}' must contain only unescaped URL path characters",
          )
        }
      }
      segments.push(Static(seg))
    }
  }
  Ok(segments)
}

///|
/// Relationship between two validated same-verb route patterns.
#derive(Debug, Eq)
pub(all) enum RouteOverlap {
  Disjoint
  Identical
  Ordered
  Ambiguous
}

///|
/// Classify overlap between two same-verb route patterns:
/// - `Disjoint`: can never match the same request path
/// - `Identical`: same static/param positions (duplicate route)
/// - `Ordered`: overlap exists, but one has strictly more static segments
/// - `Ambiguous`: overlap exists and both have equal static specificity (tie)
pub fn compare_route_patterns(
  a : Array[RouteSegment],
  b : Array[RouteSegment],
) -> RouteOverlap {
  if a.length() != b.length() {
    return Disjoint
  }
  let mut a_static = 0
  let mut b_static = 0
  let mut all_same_kind = true
  for i = 0; i < a.length(); i = i + 1 {
    match (a[i], b[i]) {
      (Static(sa), Static(sb)) => {
        if sa != sb {
          return Disjoint
        }
        a_static += 1
        b_static += 1
      }
      (Static(_), Param(_)) => {
        a_static += 1
        all_same_kind = false
      }
      (Param(_), Static(_)) => {
        b_static += 1
        all_same_kind = false
      }
      (Param(_), Param(_)) => ()
    }
  }
  if all_same_kind {
    Identical
  } else if a_static == b_static {
    Ambiguous
  } else {
    Ordered
  }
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
/// Construct an `HttpBind` mapping an operation to `(verb, path)` with an
/// optional `success_status` (default `200`).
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
/// Bind an operation to MCP using its `OpSpec.name` as the tool name.
pub fn McpBind::default(title? : String) -> McpBind {
  { tool_name: None, title, }
}

///|
/// Bind an operation to MCP under an explicit wire-safe `tool_name`.
pub fn McpBind::named(tool_name : String, title? : String) -> McpBind {
  { tool_name: Some(tool_name), title, }
}

///|
/// Resolve the effective MCP tool name, falling back to `op_name`.
pub fn McpBind::resolved_name(self : McpBind, op_name : String) -> String {
  self.tool_name.unwrap_or(op_name)
}

///|
/// Read-only Browser WebMCP binding descriptor (explicit opt-in).
/// `auto_submit` is forbidden unless `OpSpec.effect == ReadOnly` (enforced both
/// by `App::verify` and at `webbit/html` / `webbit/browser` runtime).
#derive(Debug, Eq)
pub struct WebMcpBind {
  tool_name : String?
  title : String?
  auto_submit : Bool
}

///|
/// Opt an operation into Browser WebMCP using its `OpSpec.name` as the tool name.
pub fn WebMcpBind::default(
  title? : String,
  auto_submit~ : Bool = false,
) -> WebMcpBind {
  { tool_name: None, title, auto_submit, }
}

///|
/// Opt an operation into Browser WebMCP under an explicit wire-safe `tool_name`.
pub fn WebMcpBind::named(
  tool_name : String,
  title? : String,
  auto_submit~ : Bool = false,
) -> WebMcpBind {
  { tool_name: Some(tool_name), title, auto_submit, }
}

///|
/// Resolve the effective WebMCP tool name, falling back to `op_name`.
pub fn WebMcpBind::resolved_name(self : WebMcpBind, op_name : String) -> String {
  self.tool_name.unwrap_or(op_name)
}

///|
/// Semantic error class mapping 1:1 to standard HTTP status codes.
#derive(Debug, Eq)
pub(all) enum FaultCategory {
  Validation
  Unauthorized
  Forbidden
  NotFound
  MethodNotAllowed
  Conflict
  RateLimited
  Transient
  Internal
}

///|
/// Settlement marker describing whether a write error proves no mutation
/// committed (`Known`) or leaves the write outcome unresolved (`Unknown`).
/// Carried across process boundaries as the `write_outcome` member of RFC 9457
/// Problem Details, so an agent can tell a safe retry from one that must
/// reconcile first.
#derive(Debug, Eq)
pub(all) enum WriteOutcome {
  Known
  Unknown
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
  write_outcome : WriteOutcome
}

///|
/// Copy a fault without sharing its mutable collections.
pub fn Fault::copy(self : Fault) -> Fault {
  {
    ..self,
    field_errors: self.field_errors.copy(),
    suggested_ops: self.suggested_ops.copy(),
  }
}

///|
fn Fault::make(
  code~ : String,
  category~ : FaultCategory,
  message~ : String,
  pointer? : String,
  retryable~ : Bool = false,
  retry_after_ms? : Int32,
  field_errors~ : Array[@schema.FieldError] = [],
  hint? : String,
  suggested_ops~ : Array[String] = [],
  write_outcome~ : WriteOutcome = Known,
) -> Fault {
  {
    code,
    category,
    message,
    pointer,
    retryable,
    retry_after_ms,
    field_errors,
    hint,
    suggested_ops,
    write_outcome,
  }
}

///|
/// Map this fault's `category` to its canonical HTTP status code (`422`, `401`, etc.).
pub fn Fault::http_status(self : Fault) -> Int32 {
  match self.category {
    Validation => 422
    Unauthorized => 401
    Forbidden => 403
    NotFound => 404
    MethodNotAllowed => 405
    Conflict => 409
    RateLimited => 429
    Transient => 503
    Internal => 500
  }
}

///|
/// Construct a `422 Validation` fault carrying RFC 6901 `field_errors`.
pub fn Fault::validation(
  field_errors : Array[@schema.FieldError],
  code~ : String = "input.invalid",
  message~ : String = "input validation failed",
  hint? : String,
  suggested_ops~ : Array[String] = [],
) -> Fault {
  let pointer = if field_errors.length() > 0 {
    Some(field_errors[0].pointer)
  } else {
    None
  }
  Fault::make(
    code~,
    category=Validation,
    message~,
    pointer?,
    field_errors~,
    hint=hint.unwrap_or(
      "Fix the reported JSON Pointer fields and submit again.",
    ),
    suggested_ops~,
  )
}

///|
/// Construct a `401 Unauthorized` fault when credentials are missing or invalid.
pub fn Fault::unauthorized(
  message : String,
  code~ : String = "auth.unauthorized",
) -> Fault {
  Fault::make(
    code~,
    category=Unauthorized,
    message~,
    hint="Supply valid credentials for this transport.",
  )
}

///|
/// Construct a `403 Forbidden` fault when an authenticated caller lacks permission.
pub fn Fault::forbidden(
  message : String,
  code~ : String = "auth.forbidden",
  required_scope? : String,
) -> Fault {
  let hint = match required_scope {
    Some(s) => "Caller lacks required scope '\{s}'."
    None => "Caller is not permitted to perform this operation."
  }
  Fault::make(code~, category=Forbidden, message~, hint~)
}

///|
/// Construct a `405 MethodNotAllowed` fault listing the permitted HTTP verbs.
pub fn Fault::method_not_allowed(allowed : Array[HttpMethod]) -> Fault {
  let allow_val = allowed.map(HttpMethod::as_str).join(", ")
  Fault::make(
    code="http.method_not_allowed",
    category=MethodNotAllowed,
    message="HTTP method not allowed for this path",
    hint="Retry using one of: \{allow_val}",
  )
}

///|
/// Construct a `409 Conflict` fault for domain/version conflicts or in-flight replays.
pub fn Fault::conflict(
  code~ : String,
  message~ : String,
  pointer? : String,
  retryable~ : Bool = false,
  retry_after_ms? : Int32,
  hint? : String,
  suggested_ops~ : Array[String] = [],
) -> Fault {
  Fault::make(
    code~,
    category=Conflict,
    message~,
    pointer?,
    retryable~,
    retry_after_ms?,
    hint?,
    suggested_ops~,
  )
}

///|
/// Construct a `404 NotFound` fault with optional recovery `hint` and `suggested_ops`.
pub fn Fault::not_found(
  code~ : String,
  message~ : String,
  pointer? : String,
  hint? : String,
  suggested_ops~ : Array[String] = [],
) -> Fault {
  Fault::make(
    code~,
    category=NotFound,
    message~,
    pointer?,
    hint?,
    suggested_ops~,
  )
}

///|
/// Construct a retryable `429 RateLimited` fault with backoff guidance (`retry_after_ms`).
pub fn Fault::rate_limited(
  message : String,
  retry_after_ms~ : Int32 = 1000,
  code~ : String = "rate.limited",
  hint? : String,
) -> Fault {
  Fault::make(
    code~,
    category=RateLimited,
    message~,
    retryable=true,
    retry_after_ms~,
    hint=hint.unwrap_or("Wait for retry_after_ms and retry."),
  )
}

///|
/// Construct a `503 Transient` fault for temporary upstream/storage failures.
/// Retryable by default. `retryable=false` drops `retry_after_ms` and the
/// default retry hint so clients never receive contradictory guidance.
pub fn Fault::transient(
  code~ : String,
  message~ : String,
  retry_after_ms~ : Int32 = 500,
  retryable~ : Bool = true,
  hint? : String,
) -> Fault {
  guard retryable else {
    Fault::make(code~, category=Transient, message~, hint?)
  }
  Fault::make(
    code~,
    category=Transient,
    message~,
    retryable=true,
    retry_after_ms~,
    hint=hint.unwrap_or("Temporary failure; retry with backoff."),
  )
}

///|
/// Construct a `500 Internal` fault for unexpected server-side failures.
pub fn Fault::internal(
  message : String,
  code~ : String = "internal.error",
  hint? : String,
  suggested_ops~ : Array[String] = [],
) -> Fault {
  Fault::make(code~, category=Internal, message~, hint?, suggested_ops~)
}

///|
/// Construct a non-retryable fault whose write outcome cannot be proved rolled
/// back. Returning this fault from any keyed write (whether `Required` or
/// `Optional`) skips `IdempotencyStore::abort`, keeps the claim unresolved, and
/// invokes `IdempotencyStore::abandon` so local handles can be reclaimed safely.
pub fn Fault::outcome_unknown(
  code~ : String = "idempotency.outcome_unknown",
  message~ : String = "the write outcome could not be confirmed",
  category~ : FaultCategory = Conflict,
  pointer? : String,
  hint? : String,
  suggested_ops~ : Array[String] = [],
) -> Fault {
  Fault::make(
    code~,
    category~,
    message~,
    pointer?,
    retryable=false,
    hint=hint.unwrap_or(
      "Stop automatic retries. Reconcile the original subject and idempotency key with application state before proceeding. Do not retry with a new key.",
    ),
    suggested_ops~,
    write_outcome=Unknown,
  )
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
  out["write_outcome"] = Json::string(
    match self.write_outcome {
      Known => "known"
      Unknown => "unknown"
    },
  )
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
/// Map an HTTP error status code to its canonical `FaultCategory` (shared by
/// `Fault::from_json` and `http::parse_fault_json`).
pub fn FaultCategory::from_http_status(status : Int32) -> FaultCategory {
  match status {
    401 => Unauthorized
    403 => Forbidden
    404 => NotFound
    405 => MethodNotAllowed
    408 | 502 | 503 | 504 => Transient
    409 => Conflict
    429 => RateLimited
    s if s >= 400 && s < 500 => Validation
    _ => Internal
  }
}

///|
fn fault_json_int32(v : Json?) -> Int32? {
  match v {
    Some(Number(n, ..)) =>
      if n.trunc() == n && n >= -2147483648.0 && n <= 2147483647.0 {
        Some(n.to_int())
      } else {
        None
      }
    _ => None
  }
}

///|
/// Parse an RFC 9457 Problem Details JSON object emitted by `Fault::to_json`
/// back into a structured `Fault`.
pub fn Fault::from_json(raw : Json, fallback_status~ : Int32 = 500) -> Fault? {
  guard raw is Object(m) else { return None }
  let code = match m.get("code") {
    Some(String(s)) if s != "" => s
    _ => return None
  }
  let status = match fault_json_int32(m.get("status")) {
    Some(s) if s >= 400 && s <= 599 => s
    _ => fallback_status
  }
  let category = FaultCategory::from_http_status(status)
  let message = match m.get("message") {
    Some(String(s)) => s
    _ =>
      match m.get("detail") {
        Some(String(s)) => s
        _ => "HTTP \{status} \{code}"
      }
  }
  // A missing, non-string or unrecognized marker means the peer predates the
  // wire field, so recover the codes that are unknown by construction.
  let write_outcome : WriteOutcome = match m.get("write_outcome") {
    Some(String("known")) => Known
    Some(String("unknown")) => Unknown
    _ =>
      if code == "idempotency.outcome_unknown" ||
        code == "idempotency.settle_failed" ||
        code == "http.handler_timeout" {
        Unknown
      } else {
        Known
      }
  }
  let retryable = match m.get("retryable") {
    Some(True) => true
    Some(False) => false
    // An unresolved write is never safely retryable, whatever its category.
    _ =>
      write_outcome == Known &&
      (category == RateLimited || category == Transient)
  }
  let pointer = match m.get("pointer") {
    Some(String(s)) => Some(s)
    _ => None
  }
  let retry_after_ms = match fault_json_int32(m.get("retry_after_ms")) {
    Some(ms) if ms >= 0 => Some(ms)
    _ => None
  }
  let hint = match m.get("hint") {
    Some(String(s)) => Some(s)
    _ => None
  }
  let field_errors : Array[@schema.FieldError] = []
  if m.get("field_errors") is Some(Array(items)) {
    for item in items {
      if item is Object(fm) &&
        fm.get("pointer") is Some(String(p)) &&
        fm.get("code") is Some(String(c)) &&
        fm.get("message") is Some(String(msg)) {
        field_errors.push({ pointer: p, code: c, message: msg, })
      }
    }
  }
  let suggested_ops : Array[String] = []
  if m.get("suggested_ops") is Some(Array(ops)) {
    for op in ops {
      if op is String(s) {
        suggested_ops.push(s)
      }
    }
  }
  Some(
    Fault::make(
      code~,
      category~,
      message~,
      pointer?,
      retryable~,
      retry_after_ms?,
      field_errors~,
      hint?,
      suggested_ops~,
      write_outcome~,
    ),
  )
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
  replay : ReplayPolicy
  input : @schema.Schema[I]
  output : @schema.Schema[O]
  http : HttpBind?
  mcp : McpBind?
  webmcp : WebMcpBind?
  input_samples : Array[I]
  output_samples : Array[O]
  error_samples : Array[E]
  reconcile_ops : Array[String]
  revision_pointer : String?
}

///|
/// Define a pure multi-target `OpSpec[I, O, E]` contract shared across HTTP,
/// MCP, WebMCP, and typed `App::call` / `TestHarness` invocations.
/// Set `idempotent` only when repeating the action is intrinsically safe.
/// Use `replay=Required` for writes that must carry a replay key, and set
/// `reconcile_ops` to the read/inspection operation names agents should call
/// if a keyed write lands in `idempotency.outcome_unknown` or `settle_failed`.
/// Set `revision_pointer` to the RFC 6901 pointer of the input field carrying
/// the optimistic-lock revision the caller last observed (for example
/// `"/expected_revision"`), so a client can re-pin it after a conflict.
pub fn[I, O, E] OpSpec::new(
  name~ : String,
  toolset~ : String = "default",
  summary~ : String,
  effect~ : Effect,
  idempotent~ : Bool = false,
  replay~ : ReplayPolicy = Optional,
  input~ : @schema.Schema[I],
  output~ : @schema.Schema[O],
  http? : HttpBind,
  mcp? : McpBind,
  webmcp? : WebMcpBind,
  input_samples~ : Array[I] = [],
  output_samples~ : Array[O] = [],
  error_samples~ : Array[E] = [],
  reconcile_ops~ : Array[String] = [],
  revision_pointer? : String,
) -> OpSpec[I, O, E] {
  {
    name,
    toolset,
    summary,
    effect,
    idempotent,
    replay,
    input,
    output,
    http,
    mcp,
    webmcp,
    input_samples,
    output_samples,
    error_samples,
    reconcile_ops: reconcile_ops.copy(),
    revision_pointer,
  }
}
