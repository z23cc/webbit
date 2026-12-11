///|
/// Typed outcome for direct `App::invoke` calls through `TestHarness::call`.
#derive(Debug, Eq)
pub(all) enum CallOutcome[O] {
  Ok(O)
  Fault(@spec.Fault)
  DecodeError(String)
}

///|
/// Typed outcome for `TestHarness::http_call`.
#derive(Debug, Eq)
pub(all) enum HttpCallOutcome[O] {
  Ok(Int32, O)
  Error(Int32, String)
  DecodeError(Int32, String)
}

///|
/// Typed outcome for `TestHarness::mcp_http_call` and `TestHarness::mcp_stdio_call`.
#derive(Debug, Eq)
pub(all) enum McpCallOutcome[O] {
  ToolOk(O)
  ToolFault(Json)
  ProtocolError(Int32, String)
  HttpError(Int32, String)
  DecodeError(String)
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
pub fn[Env] TestHarness::new(
  app : @core.App[Env],
  authenticator? : &@core.Authenticator,
  trusted_origins~ : Array[String] = [],
  allowed_mcp_origins~ : Array[String] = [],
  allow_loopback_mcp_origins~ : Bool = true,
  exposure~ : @mcp.ExposureMode = Direct,
  discovery~ : @http.DiscoveryConfig = @http.DiscoveryConfig::new(),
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
      mcp_handler=mcp.http_handler(),
    ),
  )
  { app, router, mcp, clock, store, trace, deps, }
}

///|
/// Collect all static verification issues across `Router::verify` (which covers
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
            "failed to decode output for '\{spec.name}': \{errs.length()} schema error(s)",
          )
      }
  }
}

///|
fn hex_digit_upper(n : Int32) -> Char {
  let digits = "0123456789ABCDEF".to_array()
  digits[n & 0xF]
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
/// Build a concrete `HttpRequest` from a typed `OpSpec` input value, expanding
/// `{param}` path segments with percent-encoding and placing remaining fields
/// in query parameters (for query-only verbs) or a JSON request body.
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
              Some(s) => path_parts.push(percent_encode_segment(s))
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

  let all_headers : Array[(String, String)] = headers.copy()
  if replay_key is Some(k) {
    all_headers.push(("idempotency-key", k))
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
    for k, v in props {
      if path_keys.contains(k) {
        continue
      }
      match v {
        Null => ()
        Array(items) =>
          for item in items {
            if json_scalar_to_wire_string(item) is Some(s) {
              query.push((k, s))
            }
          }
        other =>
          if json_scalar_to_wire_string(other) is Some(s) {
            query.push((k, s))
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
/// Execute an HTTP-bound `OpSpec` end-to-end through `Router::handle` with
/// typed input encoding and typed output decoding.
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
    Err(msg) => return DecodeError(0, msg)
  }
  let resp = self.router.handle(env, req)
  let body_str = resp.body_text().unwrap_or("")
  if resp.status < 200 || resp.status >= 300 {
    return Error(resp.status, body_str)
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
        "failed to decode HTTP output: \{errs.length()} schema error(s)",
      )
  }
}

///|
fn build_mcp_tools_call_envelope(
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
fn[O] decode_mcp_rpc_response(
  raw_json : String,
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
  if root.get("error") is Some(Object(em)) {
    let code = match em.get("code") {
      Some(Number(n, ..)) => n.to_int()
      _ => -32603
    }
    let msg = match em.get("message") {
      Some(String(s)) => s
      _ => "unknown JSON-RPC error"
    }
    return ProtocolError(code, msg)
  }
  guard root.get("result") is Some(Object(res)) else {
    return DecodeError("MCP response missing result object")
  }
  if res.get("isError") == Some(Json::boolean(true)) {
    if res.get("_meta") is Some(Object(mm)) && mm.get("webbit_fault") is Some(f) {
      return ToolFault(f)
    }
    return ToolFault(Json::object(res))
  }
  match res.get("structuredContent") {
    Some(sc) =>
      match output_schema.decode(sc) {
        Ok(v) => ToolOk(v)
        Err(errs) =>
          DecodeError(
            "failed to decode MCP structuredContent: \{errs.length()} schema error(s)",
          )
      }
    None => DecodeError("MCP tool success missing structuredContent")
  }
}

///|
/// Send an arbitrary JSON-RPC payload to Streamable HTTP `POST /mcp`.
pub async fn[Env] TestHarness::mcp_http(
  self : TestHarness[Env],
  env : Env,
  payload : Json,
  headers~ : Array[(String, String)] = [],
  protocol_version~ : String = "2025-11-25",
) -> @http.HttpResponse {
  let all_headers = headers.copy()
  all_headers.push(("mcp-protocol-version", protocol_version))
  self.router.handle(
    env,
    @http.HttpRequest::json(Post, "/mcp", payload, headers=all_headers),
  )
}

///|
/// Execute an MCP-bound `OpSpec` over Streamable HTTP `POST /mcp` with typed `I` / `O`.
pub async fn[Env, I, O, E] TestHarness::mcp_http_call(
  self : TestHarness[Env],
  spec : @spec.OpSpec[I, O, E],
  env : Env,
  input : I,
  headers~ : Array[(String, String)] = [],
  replay_key? : String,
  protocol_version~ : String = "2025-11-25",
) -> McpCallOutcome[O] {
  guard spec.mcp is Some(mcp_bind) else {
    return DecodeError("operation '\{spec.name}' has no McpBind")
  }
  let tool_name = mcp_bind.resolved_name(spec.name)
  let payload = build_mcp_tools_call_envelope(
    Str("tk-http"),
    tool_name,
    spec.input.encode(input),
    replay_key,
  )
  let resp = self.mcp_http(env, payload, headers~, protocol_version~)
  let text = resp.body_text().unwrap_or("")
  if resp.status != 200 {
    return HttpError(resp.status, text)
  }
  decode_mcp_rpc_response(text, spec.output)
}

///|
/// Execute an MCP-bound `OpSpec` over Sans-IO `StdioSession` (stamped with
/// `CredentialMode::StdioLauncher`) with typed `I` / `O`.
pub async fn[Env, I, O, E] TestHarness::mcp_stdio_call(
  self : TestHarness[Env],
  spec : @spec.OpSpec[I, O, E],
  env : Env,
  input : I,
  identity~ : @core.Identity,
  replay_key? : String,
) -> McpCallOutcome[O] {
  guard spec.mcp is Some(mcp_bind) else {
    return DecodeError("operation '\{spec.name}' has no McpBind")
  }
  let session = @mcp.StdioSession::new(self.mcp, identity~)
  let tool_name = mcp_bind.resolved_name(spec.name)
  let payload = build_mcp_tools_call_envelope(
    Int(1L),
    tool_name,
    spec.input.encode(input),
    replay_key,
  )
  match session.handle_json(env, payload) {
    Write(frame) =>
      decode_mcp_rpc_response(@utf8.decode_lossy(frame), spec.output)
    NoOutput => DecodeError("STDIO session produced NoOutput for tools/call")
    Cancel(_) => DecodeError("STDIO session unexpectedly produced Cancel")
  }
}

///|
/// Drain any `HttpResponse` (including `Body::Stream` SSE producers) into
/// `(wire_text, flush_count)` using `MemoryBodySink`.
pub async fn drain_body(resp : @http.HttpResponse) -> (String, Int32) {
  match resp.body {
    Empty => ("", 0)
    Text(s) => (s, 0)
    Bytes(b) => (@utf8.decode_lossy(b), 0)
    Stream(producer) => {
      let sink = @http.MemoryBodySink::new()
      producer(sink as &@http.BodySink)
      (sink.to_text(), sink.flushes)
    }
  }
}
