///|
/// Transport-neutral structured fault view parsed identically from direct
/// `Fault`, HTTP RFC 9457 `application/problem+json`, and MCP `_meta.webbit_fault`.
#derive(Debug, Eq)
pub struct FaultView {
  code : String
  status : Int32
  retryable : Bool
  retry_after_ms : Int32?
  hint : String?
  pointer : String?
  field_errors : Array[@schema.FieldError]
  suggested_ops : Array[String]
}

///|
/// Project a `@spec.Fault` into a transport-neutral `FaultView`.
pub fn FaultView::from_fault(f : @spec.Fault) -> FaultView {
  {
    code: f.code,
    status: f.http_status(),
    retryable: f.retryable,
    retry_after_ms: f.retry_after_ms,
    hint: f.hint,
    pointer: f.pointer,
    field_errors: f.field_errors,
    suggested_ops: f.suggested_ops,
  }
}

///|
fn json_exact_int32(v : Json) -> Int32? {
  match v {
    Number(n, ..) =>
      if n.trunc() == n && n >= -2147483648.0 && n <= 2147483647.0 {
        Some(n.to_int())
      } else {
        None
      }
    _ => None
  }
}

///|
/// Strictly parse an RFC 9457 Problem Details or MCP `_meta.webbit_fault` JSON
/// payload into a `FaultView`, returning `None` if any recovery field is malformed.
pub fn FaultView::from_json(raw : Json) -> FaultView? {
  guard raw is Object(m) else { return None }
  guard m.get("code") is Some(String(code)) else { return None }
  let status = match m.get("status") {
    Some(v) =>
      match json_exact_int32(v) {
        Some(st) if st >= 100 && st <= 599 => st
        _ => return None
      }
    None => return None
  }
  let retryable = match m.get("retryable") {
    Some(True) => true
    Some(False) => false
    _ => return None
  }
  let retry_after_ms = match m.get("retry_after_ms") {
    None => None
    Some(v) =>
      match json_exact_int32(v) {
        Some(ms) => Some(ms)
        None => return None
      }
  }
  let hint = match m.get("hint") {
    None => None
    Some(String(s)) => Some(s)
    Some(_) => return None
  }
  let pointer = match m.get("pointer") {
    None => None
    Some(String(s)) => Some(s)
    Some(_) => return None
  }
  let field_errors : Array[@schema.FieldError] = []
  match m.get("field_errors") {
    None => ()
    Some(Array(items)) =>
      for item in items {
        if item is Object(fm) &&
          fm.get("pointer") is Some(String(p)) &&
          fm.get("code") is Some(String(c)) &&
          fm.get("message") is Some(String(msg)) {
          field_errors.push({ pointer: p, code: c, message: msg, })
        } else {
          return None
        }
      }
    Some(_) => return None
  }
  let suggested_ops : Array[String] = []
  match m.get("suggested_ops") {
    None => ()
    Some(Array(ops)) =>
      for op in ops {
        if op is String(s) {
          suggested_ops.push(s)
        } else {
          return None
        }
      }
    Some(_) => return None
  }
  Some({
    code,
    status,
    retryable,
    retry_after_ms,
    hint,
    pointer,
    field_errors,
    suggested_ops,
  })
}

///|
/// Typed outcome for direct `App::invoke` calls through `TestHarness::call`.
#derive(Debug, Eq)
pub(all) enum CallOutcome[O] {
  Ok(O)
  Fault(@spec.Fault)
  DecodeError(String)
}

///|
/// Extract a `FaultView` when this call returned `Fault(_)`.
pub fn[O] CallOutcome::fault_view(self : CallOutcome[O]) -> FaultView? {
  match self {
    Fault(f) => Some(FaultView::from_fault(f))
    _ => None
  }
}

///|
/// Typed outcome for `TestHarness::http_call`.
#derive(Debug, Eq)
pub(all) enum HttpCallOutcome[O] {
  Ok(Int32, O)
  EmptyOk(Int32)
  HttpFault(Int32, FaultView, String)
  RawError(Int32, String)
  BuildError(String)
  DecodeError(Int32, String)
}

///|
/// Extract a `FaultView` when this HTTP call returned `HttpFault(_)`.
pub fn[O] HttpCallOutcome::fault_view(self : HttpCallOutcome[O]) -> FaultView? {
  match self {
    HttpFault(_, fv, _) => Some(fv)
    _ => None
  }
}

///|
/// Typed outcome for `TestHarness::mcp_http_call` and `TestHarness::mcp_stdio_call`.
#derive(Debug, Eq)
pub(all) enum McpCallOutcome[O] {
  ToolOk(O)
  ToolFault(FaultView, Json)
  ProtocolError(Int32, String)
  HttpError(Int32, FaultView?, String)
  BuildError(String)
  DecodeError(String)
}

///|
/// Extract a `FaultView` when this MCP call returned `ToolFault(_)` or an HTTP problem `HttpError(_)`.
pub fn[O] McpCallOutcome::fault_view(self : McpCallOutcome[O]) -> FaultView? {
  match self {
    ToolFault(fv, _) => Some(fv)
    HttpError(_, fv, _) => fv
    _ => None
  }
}

///|
/// Zero-port in-process test harness unifying `App`, `Router`, `McpServer`,
/// `VirtualClock`, `MemoryIdempotencyStore`, and `MemoryTraceSink` with ONE
/// shared `RuntimeDeps` instance across direct, HTTP, MCP HTTP, and STDIO calls.
pub struct TestHarness[Env] {
  app : @core.App[Env]
  router : @http.Router[Env]
  mcp : @mcp.McpServer[Env]
  clock : VirtualClock
  store : @core.MemoryIdempotencyStore
  trace : @core.MemoryTraceSink
  deps : @core.RuntimeDeps
}

///|
/// Assemble a zero-port `TestHarness[Env]` sharing one `VirtualClock`,
/// `MemoryIdempotencyStore`, and `MemoryTraceSink` across HTTP, MCP HTTP, and STDIO.
pub fn[Env] TestHarness::new(
  app : @core.App[Env],
  authenticator? : &@core.Authenticator,
  trusted_origins~ : Array[String] = [],
  allowed_mcp_origins~ : Array[String] = [],
  allow_loopback_mcp_origins~ : Bool = true,
  exposure~ : @mcp.ExposureMode = Direct,
  server_info~ : @mcp.ServerInfo = @mcp.ServerInfo::new(),
  discovery~ : @http.DiscoveryConfig = @http.DiscoveryConfig::new(),
  mount_discovery~ : Bool = true,
  replay_ttl_ms~ : Int32 = 86_400_000,
  start_ms~ : Int64 = 1_000L,
) -> TestHarness[Env] {
  let clock = VirtualClock::new(start_ms~)
  let store = clock.idempotency_store()
  let trace = @core.MemoryTraceSink::new()
  let deps = @core.RuntimeDeps::new(
    idempotency=store as &@core.IdempotencyStore,
    trace=trace as &@core.TraceSink,
    replay_ttl_ms~,
  )
  let mcp = @mcp.McpServer::new(
    app,
    config=@mcp.McpConfig::new(
      server_info~,
      exposure~,
      allowed_origins=allowed_mcp_origins,
      allow_loopback_origins=allow_loopback_mcp_origins,
      deps~,
    ),
  )
  let router = @http.Router::new(
    app,
    authenticator?,
    config=@http.RouterConfig::new(
      trusted_origins~,
      discovery~,
      deps~,
      mount_discovery~,
      mcp_handler=mcp.http_handler(),
    ),
  )
  { app, router, mcp, clock, store, trace, deps, }
}

///|
/// Collect all static verification issues across `Router::verify` (covering
/// `App::verify`, route overlaps, and `/llms.txt` budget) AND `McpServer::verify`.
pub fn[Env] TestHarness::verify(
  self : TestHarness[Env],
  strict~ : Bool = true,
) -> Array[@core.VerifyIssue] {
  let issues = self.router.verify(strict~)
  for issue in self.mcp.verify() {
    issues.push(issue)
  }
  issues
}

///|
fn format_schema_errors(errs : Array[@schema.FieldError]) -> String {
  errs.map(e => "\{e.pointer}:\{e.code}(\{e.message})").join(", ")
}

///|
/// Invoke an operation directly via `App::invoke` with strongly typed `I` / `O`.
pub async fn[Env, I, O, E] TestHarness::call(
  self : TestHarness[Env],
  spec : @spec.OpSpec[I, O, E],
  env : Env,
  input : I,
  principal? : @core.Principal,
  replay_key? : String,
) -> CallOutcome[O] {
  let req = match replay_key {
    Some(k) => @core.RequestMeta::new(replay_key=k)
    None => @core.RequestMeta::default()
  }
  match
    self.app.invoke(
      spec.name,
      env,
      principal,
      spec.input.encode(input),
      deps=self.deps,
      req~,
    ) {
    Err(fault) => Fault(fault)
    Ok(out_json) =>
      match spec.output.decode(out_json) {
        Ok(val) => Ok(val)
        Err(errs) =>
          DecodeError(
            "failed to decode output for '\{spec.name}': \{format_schema_errors(errs)}",
          )
      }
  }
}

///|
fn hex_digit_upper(n : Int32) -> Char {
  match n & 0xF {
    0 => '0'
    1 => '1'
    2 => '2'
    3 => '3'
    4 => '4'
    5 => '5'
    6 => '6'
    7 => '7'
    8 => '8'
    9 => '9'
    10 => 'A'
    11 => 'B'
    12 => 'C'
    13 => 'D'
    14 => 'E'
    _ => 'F'
  }
}

///|
fn is_unreserved_uri_byte(b : Byte) -> Bool {
  let c = b.to_int()
  (c >= 'A'.to_int() && c <= 'Z'.to_int()) ||
  (c >= 'a'.to_int() && c <= 'z'.to_int()) ||
  (c >= '0'.to_int() && c <= '9'.to_int()) ||
  c == '-'.to_int() ||
  c == '.'.to_int() ||
  c == '_'.to_int() ||
  c == '~'.to_int()
}

///|
/// Percent-encode a single concrete path segment so reserved chars like `/`
/// and `%` remain inside that segment when routed through `Router`.
pub fn percent_encode_segment(raw : String) -> String {
  let bytes = @utf8.encode(raw)
  let buf = StringBuilder()
  for b in bytes {
    if is_unreserved_uri_byte(b) {
      buf.write_char(b.to_int().unsafe_to_char())
    } else {
      let v = b.to_int()
      buf.write_char('%')
      buf.write_char(hex_digit_upper((v >> 4) & 0xF))
      buf.write_char(hex_digit_upper(v & 0xF))
    }
  }
  buf.to_string()
}

///|
fn json_scalar_to_wire_string(val : Json) -> String? {
  match val {
    String(s) => Some(s)
    True => Some("true")
    False => Some("false")
    Number(n, repr~) =>
      match repr {
        Some(r) => Some(r)
        None =>
          if n.trunc() == n && n >= -2147483648.0 && n <= 2147483647.0 {
            Some(n.to_int().to_string())
          } else {
            Some(n.to_string())
          }
      }
    _ => None
  }
}

///|
fn merge_singleton_header(
  headers : Array[(String, String)],
  lower_name : String,
  value : String,
) -> Result[Array[(String, String)], String] {
  let out : Array[(String, String)] = []
  let mut existing : String? = None
  for pair in headers {
    if pair.0.to_lower() == lower_name {
      match existing {
        Some(prev) if prev != pair.1 =>
          return Err("conflicting duplicate '\{lower_name}' headers")
        Some(_) => ()
        None => existing = Some(pair.1)
      }
    } else {
      out.push(pair)
    }
  }
  match existing {
    Some(prev) =>
      if prev != value {
        return Err(
          "conflicting '\{lower_name}' header ('\{prev}') and explicit argument ('\{value}')",
        )
      } else {
        out.push((lower_name, prev))
      }
    None => out.push((lower_name, value))
  }
  Ok(out)
}

///|
fn replace_header(
  headers : Array[(String, String)],
  lower_name : String,
  value : String,
) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  for pair in headers {
    if pair.0.to_lower() != lower_name {
      out.push(pair)
    }
  }
  out.push((lower_name, value))
  out
}

///|
fn has_header(headers : Array[(String, String)], lower_name : String) -> Bool {
  for pair in headers {
    if pair.0.to_lower() == lower_name {
      return true
    }
  }
  false
}

///|
fn strip_header(
  headers : Array[(String, String)],
  lower_name : String,
) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  for pair in headers {
    if pair.0.to_lower() != lower_name {
      out.push(pair)
    }
  }
  out
}

///|
/// Build a concrete `HttpRequest` from a typed `OpSpec` input value, expanding
/// `{param}` path segments with percent-encoding and placing remaining fields
/// in query parameters (for query-only verbs) or a JSON request body.
/// Rejects unrepresentable values (empty or dot path segments, non-scalar query
/// values, explicit nulls, or empty arrays whose omission alters the decoded input).
pub fn[I, O, E] build_http_request(
  spec : @spec.OpSpec[I, O, E],
  input : I,
  headers~ : Array[(String, String)] = [],
  replay_key? : String,
) -> Result[@http.HttpRequest, String] {
  guard spec.http is Some(http_bind) else {
    return Err("operation '\{spec.name}' has no HttpBind")
  }
  let segments = match @spec.parse_route_path(http_bind.path) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let encoded = spec.input.encode(input)
  let props : Map[String, Json] = match encoded {
    Object(m) => m
    _ =>
      return Err("operation '\{spec.name}' input did not encode to JSON object")
  }
  let path_keys : Set[String] = Set([])
  let path_parts : Array[String] = []
  for seg in segments {
    match seg {
      Static(lit) => path_parts.push(lit)
      Param(name) => {
        path_keys.insert(name)
        match props.get(name) {
          Some(v) =>
            match json_scalar_to_wire_string(v) {
              Some(s) => {
                if s == "" || s == "." || s == ".." {
                  return Err(
                    "path parameter '\{name}' on '\{spec.name}' cannot be empty or a dot segment",
                  )
                }
                path_parts.push(percent_encode_segment(s))
              }
              None =>
                return Err(
                  "path parameter '\{name}' on '\{spec.name}' is not a scalar",
                )
            }
          None =>
            return Err("missing path parameter '\{name}' on '\{spec.name}'")
        }
      }
    }
  }
  let concrete_path = if path_parts.length() == 0 {
    "/"
  } else {
    "/" + path_parts.join("/")
  }

  let all_headers = match replay_key {
    Some(k) =>
      match merge_singleton_header(headers, "idempotency-key", k) {
        Ok(hs) => hs
        Err(msg) => return Err(msg)
      }
    None => headers.copy()
  }

  let is_body_verb = http_bind.verb == Post ||
    http_bind.verb == Put ||
    http_bind.verb == Patch
  if is_body_verb {
    let body_map : Map[String, Json] = Map([])
    for k, v in props {
      if !path_keys.contains(k) {
        body_map[k] = v
      }
    }
    Ok(
      @http.HttpRequest::json(
        http_bind.verb,
        concrete_path,
        Json::object(body_map),
        headers=all_headers,
      ),
    )
  } else {
    let query : Array[(String, String)] = []
    let reconstructed : Map[String, Json] = Map([])
    let omitted_keys : Array[String] = []
    for k, v in props {
      if path_keys.contains(k) {
        reconstructed[k] = v
        continue
      }
      match v {
        Null => omitted_keys.push(k)
        Array(items) =>
          if items.length() == 0 {
            omitted_keys.push(k)
          } else {
            let arr_vals : Array[Json] = []
            for item in items {
              match json_scalar_to_wire_string(item) {
                Some(s) => {
                  query.push((k, s))
                  arr_vals.push(item)
                }
                None =>
                  return Err(
                    "query array parameter '\{k}' on '\{spec.name}' contains non-scalar element",
                  )
              }
            }
            reconstructed[k] = Json::array(arr_vals)
          }
        other =>
          match json_scalar_to_wire_string(other) {
            Some(s) => {
              query.push((k, s))
              reconstructed[k] = other
            }
            None =>
              return Err(
                "query parameter '\{k}' on '\{spec.name}' cannot represent non-scalar value",
              )
          }
      }
    }
    if omitted_keys.length() > 0 {
      match
        (
          spec.input.decode(Json::object(reconstructed)),
          spec.input.decode(encoded),
        ) {
        (Ok(decoded_omitted), Ok(_)) =>
          if spec.input.encode(decoded_omitted) != encoded {
            let names = omitted_keys.join(", ")
            return Err(
              "query parameters [\{names}] on '\{spec.name}' cannot be represented losslessly in URL query strings",
            )
          }
        (Err(errs_omitted), Err(errs_encoded)) =>
          if errs_omitted != errs_encoded {
            let names = omitted_keys.join(", ")
            return Err(
              "query parameters [\{names}] on '\{spec.name}' alter validation errors when omitted from URL query strings",
            )
          }
        _ => {
          let names = omitted_keys.join(", ")
          return Err(
            "query parameters [\{names}] on '\{spec.name}' cannot be omitted without altering validation outcome",
          )
        }
      }
    }
    Ok(
      @http.HttpRequest::new(
        http_bind.verb,
        concrete_path,
        query~,
        headers=all_headers,
      ),
    )
  }
}

///|
/// Dispatch a raw `HttpRequest` through the harness `Router`.
pub async fn[Env] TestHarness::http(
  self : TestHarness[Env],
  env : Env,
  req : @http.HttpRequest,
) -> @http.HttpResponse {
  self.router.handle(env, req)
}

///|
fn parse_fault_from_text(body_str : String) -> FaultView? {
  let parsed = try @json.parse(body_str) catch {
    _ => return None
  } noraise {
    v => v
  }
  FaultView::from_json(parsed)
}

///|
/// Execute an HTTP-bound `OpSpec` end-to-end through `Router::handle` with
/// typed input encoding and typed output decoding (or `EmptyOk` for bodyless
/// 2xx responses such as `HEAD` / `204`).
pub async fn[Env, I, O, E] TestHarness::http_call(
  self : TestHarness[Env],
  spec : @spec.OpSpec[I, O, E],
  env : Env,
  input : I,
  headers~ : Array[(String, String)] = [],
  replay_key? : String,
) -> HttpCallOutcome[O] {
  let req = match build_http_request(spec, input, headers~, replay_key?) {
    Ok(r) => r
    Err(msg) => return BuildError(msg)
  }
  match self.router.resolve_op_name(req.verb, req.path) {
    Some(resolved) if resolved == spec.name => ()
    Some(other) =>
      return BuildError(
        "HTTP path '\{req.path}' for '\{spec.name}' is shadowed by operation '\{other}'",
      )
    None =>
      return BuildError(
        "HTTP path '\{req.path}' for '\{spec.name}' does not route to '\{spec.name}' (shadowed by a reserved mount, RawRoute, or unregistered)",
      )
  }
  let resp = self.router.handle(env, req)
  let body_str = resp.body_text().unwrap_or("")
  if resp.status < 200 || resp.status >= 300 {
    return match parse_fault_from_text(body_str) {
      Some(fv) => HttpFault(resp.status, fv, body_str)
      None => RawError(resp.status, body_str)
    }
  }
  if req.verb == Head || resp.status == 204 {
    if !(resp.body is Empty) {
      return DecodeError(
        resp.status,
        "bodyless HTTP \{resp.status} response unexpectedly carried a non-empty body",
      )
    }
    return EmptyOk(resp.status)
  }
  if resp.body is Empty {
    return EmptyOk(resp.status)
  }
  let parsed = try @json.parse(body_str) catch {
    _ => return DecodeError(resp.status, "HTTP response is not valid JSON")
  } noraise {
    v => v
  }
  match spec.output.decode(parsed) {
    Ok(val) => Ok(resp.status, val)
    Err(errs) =>
      DecodeError(
        resp.status,
        "failed to decode HTTP output: \{format_schema_errors(errs)}",
      )
  }
}

///|
fn build_direct_tools_call_envelope(
  id : @mcp.JsonRpcId,
  tool_name : String,
  arguments : Json,
  replay_key : String?,
) -> Json {
  let params : Map[String, Json] = Map([
    ("name", Json::string(tool_name)),
    ("arguments", arguments),
  ])
  if replay_key is Some(k) {
    params["_meta"] = Json::object(Map([("idempotencyKey", Json::string(k))]))
  }
  Json::object(
    Map([
      ("jsonrpc", Json::string("2.0")),
      ("id", id.to_json()),
      ("method", Json::string("tools/call")),
      ("params", Json::object(params)),
    ]),
  )
}

///|
fn build_progressive_tools_call_envelope(
  id : @mcp.JsonRpcId,
  tool_name : String,
  arguments : Json,
  replay_key : String?,
) -> Json {
  let inner : Map[String, Json] = Map([
    ("tool_name", Json::string(tool_name)),
    ("arguments", arguments),
  ])
  if replay_key is Some(k) {
    inner["idempotency_key"] = Json::string(k)
  }
  Json::object(
    Map([
      ("jsonrpc", Json::string("2.0")),
      ("id", id.to_json()),
      ("method", Json::string("tools/call")),
      (
        "params",
        Json::object(
          Map([
            ("name", Json::string("webbit_call_op")),
            ("arguments", Json::object(inner)),
          ]),
        ),
      ),
    ]),
  )
}

///|
fn expected_structured_content(payload : Json) -> Json {
  match payload {
    Object(_) => payload
    other => Json::object(Map([("value", other)]))
  }
}

///|
fn[O] decode_mcp_rpc_response(
  raw_json : String,
  expected_id : @mcp.JsonRpcId,
  output_schema : @schema.Schema[O],
) -> McpCallOutcome[O] {
  let parsed = try @json.parse(raw_json) catch {
    _ => return DecodeError("MCP response is not valid JSON")
  } noraise {
    v => v
  }
  guard parsed is Object(root) else {
    return DecodeError("MCP response is not a JSON object")
  }
  if root.get("jsonrpc") != Some(Json::string("2.0")) {
    return DecodeError("MCP response missing jsonrpc:'2.0'")
  }
  if root.get("id") != Some(expected_id.to_json()) {
    return DecodeError("MCP response id did not match sent request id")
  }
  let has_result = root.contains("result")
  let has_error = root.contains("error")
  if has_result && has_error {
    return DecodeError("MCP response contains both result and error")
  }
  if root.get("error") is Some(Object(em)) {
    let code = match em.get("code") {
      Some(Number(n, ..)) => n.to_int()
      _ => return DecodeError("MCP JSON-RPC error missing numeric code")
    }
    let msg = match em.get("message") {
      Some(String(s)) => s
      _ => return DecodeError("MCP JSON-RPC error missing string message")
    }
    return ProtocolError(code, msg)
  }
  guard root.get("result") is Some(Object(res)) else {
    return DecodeError("MCP response missing result object")
  }
  let text_payload = match res.get("content") {
    Some(Array(blocks)) if blocks.length() > 0 =>
      match blocks[0] {
        Object(b0) if b0.get("type") == Some(Json::string("text")) =>
          match b0.get("text") {
            Some(String(t)) => t
            _ => return DecodeError("MCP content[0] missing string text")
          }
        _ => return DecodeError("MCP content[0] is not a TextContent block")
      }
    _ => return DecodeError("MCP tool result missing non-empty content array")
  }

  let is_error = match res.get("isError") {
    None => false
    Some(True) => true
    Some(False) => false
    Some(_) => return DecodeError("MCP tool result isError must be a boolean")
  }
  if is_error {
    let meta_fault = match res.get("_meta") {
      Some(Object(mm)) =>
        match mm.get("webbit_fault") {
          Some(f) => f
          None =>
            return DecodeError("MCP isError result missing _meta.webbit_fault")
        }
      _ => return DecodeError("MCP isError result missing _meta object")
    }
    let text_fault = try @json.parse(text_payload) catch {
      _ => return DecodeError("MCP isError content[0].text is not valid JSON")
    } noraise {
      v => v
    }
    if text_fault != meta_fault {
      return DecodeError(
        "MCP isError content[0].text did not match _meta.webbit_fault",
      )
    }
    return match FaultView::from_json(meta_fault) {
      Some(fv) => ToolFault(fv, meta_fault)
      None => DecodeError("MCP isError result did not carry a valid Fault JSON")
    }
  }

  let payload_json = try @json.parse(text_payload) catch {
    _ => return DecodeError("MCP TextContent payload is not valid JSON")
  } noraise {
    v => v
  }
  let expected_sc = expected_structured_content(payload_json)
  if res.get("structuredContent") != Some(expected_sc) {
    return DecodeError(
      "MCP structuredContent did not match serialized TextContent payload",
    )
  }
  match output_schema.decode(payload_json) {
    Ok(v) => ToolOk(v)
    Err(errs) =>
      DecodeError(
        "failed to decode MCP tool output: \{format_schema_errors(errs)}",
      )
  }
}

///|
fn validate_rpc_result_object(
  raw_json : String,
  expected_id : @mcp.JsonRpcId,
  label : String,
) -> Result[Map[String, Json], String] {
  let parsed = try @json.parse(raw_json) catch {
    _ => return Err("\{label} response is not valid JSON")
  } noraise {
    v => v
  }
  guard parsed is Object(root) else {
    return Err("\{label} response is not a JSON object")
  }
  if root.get("jsonrpc") != Some(Json::string("2.0")) {
    return Err("\{label} response missing jsonrpc:'2.0'")
  }
  if root.get("id") != Some(expected_id.to_json()) {
    return Err("\{label} response id did not match sent request id")
  }
  if root.contains("error") {
    return Err("\{label} response unexpectedly contains an error member")
  }
  guard root.get("result") is Some(Object(res)) else {
    return Err("\{label} response missing result object")
  }
  Ok(res)
}

///|
fn extract_tools_list_names(
  raw_json : String,
  expected_id : @mcp.JsonRpcId,
) -> Result[Array[String], String] {
  let res = match
    validate_rpc_result_object(raw_json, expected_id, "tools/list") {
    Ok(r) => r
    Err(msg) => return Err(msg)
  }
  guard res.get("tools") is Some(Array(tools)) else {
    return Err("tools/list result missing tools array")
  }
  let names : Array[String] = []
  for t in tools {
    if t is Object(tm) && tm.get("name") is Some(String(n)) {
      names.push(n)
    } else {
      return Err("tools/list contains malformed tool descriptor")
    }
  }
  Ok(names)
}

///|
fn resolve_mcp_http_headers(
  headers : Array[(String, String)],
  protocol_version : String?,
) -> Result[Array[(String, String)], String] {
  match protocol_version {
    Some(ver) => merge_singleton_header(headers, "mcp-protocol-version", ver)
    None => {
      let mut has_ver = false
      for pair in headers {
        if pair.0.to_lower() == "mcp-protocol-version" {
          has_ver = true
          break
        }
      }
      if has_ver {
        Ok(headers.copy())
      } else {
        let out = headers.copy()
        out.push(("mcp-protocol-version", "2025-11-25"))
        Ok(out)
      }
    }
  }
}

///|
/// Send an arbitrary JSON-RPC payload to Streamable HTTP `POST /mcp`.
/// Preserves a caller-supplied `MCP-Protocol-Version` header unless
/// `protocol_version` is explicitly supplied with a different value.
pub async fn[Env] TestHarness::mcp_http(
  self : TestHarness[Env],
  env : Env,
  payload : Json,
  headers~ : Array[(String, String)] = [],
  protocol_version? : String,
) -> @http.HttpResponse {
  let effective_headers = match
    resolve_mcp_http_headers(headers, protocol_version) {
    Ok(hs) => hs
    Err(msg) =>
      return @http.HttpResponse::problem(
        @spec.Fault::validation(
          [
            {
              pointer: "/headers/mcp-protocol-version",
              code: "input.duplicate_conflict",
              message: msg,
            },
          ],
          code="input.duplicate_conflict",
          message=msg,
        ),
      )
  }
  self.router.handle(
    env,
    @http.HttpRequest::json(Post, "/mcp", payload, headers=effective_headers),
  )
}

///|
/// Execute an MCP-bound `OpSpec` over Streamable HTTP `POST /mcp` with typed `I` / `O`.
/// Automatically uses `webbit_call_op` when Progressive discovery is active for
/// the caller's credentials, and validates full JSON-RPC 2.0 + MCP envelope correlation.
pub async fn[Env, I, O, E] TestHarness::mcp_http_call(
  self : TestHarness[Env],
  spec : @spec.OpSpec[I, O, E],
  env : Env,
  input : I,
  headers~ : Array[(String, String)] = [],
  replay_key? : String,
  protocol_version? : String,
) -> McpCallOutcome[O] {
  guard spec.mcp is Some(mcp_bind) else {
    return BuildError("operation '\{spec.name}' has no McpBind")
  }
  let effective_headers = match
    resolve_mcp_http_headers(headers, protocol_version) {
    Ok(hs) => hs
    Err(msg) => return BuildError(msg)
  }

  let mut use_progressive = false
  if self.mcp.config.exposure is Progressive(_) {
    let list_req = Json::object(
      Map([
        ("jsonrpc", Json::string("2.0")),
        ("id", Json::string("tk-list")),
        ("method", Json::string("tools/list")),
      ]),
    )
    let list_resp = self.router.handle(
      env,
      @http.HttpRequest::json(Post, "/mcp", list_req, headers=effective_headers),
    )
    let list_text = list_resp.body_text().unwrap_or("")
    if list_resp.status != 200 {
      return HttpError(
        list_resp.status,
        parse_fault_from_text(list_text),
        list_text,
      )
    }
    match extract_tools_list_names(list_text, Str("tk-list")) {
      Ok(names) => use_progressive = names.contains("webbit_call_op")
      Err(msg) => return DecodeError(msg)
    }
  }

  let tool_name = mcp_bind.resolved_name(spec.name)
  let req_id : @mcp.JsonRpcId = Str("tk-http")
  let encoded_in = spec.input.encode(input)
  let payload = if use_progressive {
    build_progressive_tools_call_envelope(
      req_id, tool_name, encoded_in, replay_key,
    )
  } else {
    build_direct_tools_call_envelope(req_id, tool_name, encoded_in, replay_key)
  }
  let resp = self.router.handle(
    env,
    @http.HttpRequest::json(Post, "/mcp", payload, headers=effective_headers),
  )
  let text = resp.body_text().unwrap_or("")
  if resp.status != 200 {
    return HttpError(resp.status, parse_fault_from_text(text), text)
  }
  decode_mcp_rpc_response(text, req_id, spec.output)
}

///|
/// Execute an MCP-bound `OpSpec` over Sans-IO `StdioSession` (stamped with
/// `CredentialMode::StdioLauncher`) with typed `I` / `O`.
/// Automatically uses `webbit_call_op` when Progressive discovery is active for
/// `identity`, and validates full JSON-RPC 2.0 + MCP envelope correlation.
pub async fn[Env, I, O, E] TestHarness::mcp_stdio_call(
  self : TestHarness[Env],
  spec : @spec.OpSpec[I, O, E],
  env : Env,
  input : I,
  identity~ : @core.Identity,
  replay_key? : String,
) -> McpCallOutcome[O] {
  guard spec.mcp is Some(mcp_bind) else {
    return BuildError("operation '\{spec.name}' has no McpBind")
  }
  let session = @mcp.StdioSession::new(self.mcp, identity~)

  let mut use_progressive = false
  if self.mcp.config.exposure is Progressive(_) {
    let list_req = Json::object(
      Map([
        ("jsonrpc", Json::string("2.0")),
        ("id", Json::number(0.0)),
        ("method", Json::string("tools/list")),
      ]),
    )
    match session.handle_json(env, list_req) {
      Write(frame) =>
        match extract_tools_list_names(@utf8.decode_lossy(frame), Int(0L)) {
          Ok(names) => use_progressive = names.contains("webbit_call_op")
          Err(msg) => return DecodeError(msg)
        }
      _ =>
        return DecodeError("STDIO tools/list did not return a response frame")
    }
  }

  let tool_name = mcp_bind.resolved_name(spec.name)
  let req_id : @mcp.JsonRpcId = Int(1L)
  let encoded_in = spec.input.encode(input)
  let payload = if use_progressive {
    build_progressive_tools_call_envelope(
      req_id, tool_name, encoded_in, replay_key,
    )
  } else {
    build_direct_tools_call_envelope(req_id, tool_name, encoded_in, replay_key)
  }
  match session.handle_json(env, payload) {
    Write(frame) =>
      decode_mcp_rpc_response(@utf8.decode_lossy(frame), req_id, spec.output)
    NoOutput => DecodeError("STDIO session produced NoOutput for tools/call")
    Cancel(_) => DecodeError("STDIO session unexpectedly produced Cancel")
  }
}

///|
/// Drain any `HttpResponse` (including `Body::Stream` SSE producers) into a
/// caller-owned `MemoryBodySink` so partial chunks remain inspectable even if
/// the producer raises or is cancelled by a timeout.
pub async fn drain_body_into(
  resp : @http.HttpResponse,
  sink : @http.MemoryBodySink,
) -> Unit {
  match resp.body {
    Empty => ()
    Text(s) => @http.BodySink::write(sink, @utf8.encode(s))
    Bytes(b) => @http.BodySink::write(sink, b)
    Stream(producer) => producer(sink as &@http.BodySink)
  }
}

///|
/// Convenience helper draining a finite `HttpResponse` into `(wire_text, flush_count)`.
pub async fn drain_body(resp : @http.HttpResponse) -> (String, Int32) {
  let sink = @http.MemoryBodySink::new()
  drain_body_into(resp, sink)
  (sink.to_text(), sink.flushes)
}
