///|
fn is_all_digits(s : String) -> Bool {
  if s.length() == 0 {
    return false
  }
  for ch in s {
    if ch < '0' || ch > '9' {
      return false
    }
  }
  true
}

///|
fn is_loopback_host_port(host_port : String) -> Bool {
  if host_port == "localhost" ||
    host_port == "127.0.0.1" ||
    host_port == "[::1]" {
    return true
  }
  if host_port.has_prefix("localhost:") {
    return is_all_digits(host_port[10:].to_owned())
  }
  if host_port.has_prefix("127.0.0.1:") {
    return is_all_digits(host_port[10:].to_owned())
  }
  if host_port.has_prefix("[::1]:") {
    return is_all_digits(host_port[6:].to_owned())
  }
  false
}

///|
/// Return true iff `origin` is strictly an `http://` or `https://` loopback
/// origin (`localhost`, `127.0.0.1`, or `[::1]` with optional numeric port).
/// Rejects lookalikes such as `http://localhost.evil.com` or `http://127.0.0.1@evil.com`.
pub fn is_loopback_origin(origin : String) -> Bool {
  let lower = origin.to_lower()
  if lower.has_prefix("http://") {
    is_loopback_host_port(lower[7:].to_owned())
  } else if lower.has_prefix("https://") {
    is_loopback_host_port(lower[8:].to_owned())
  } else {
    false
  }
}

///|
fn is_allowed_mcp_origin(config : McpConfig, origin : String) -> Bool {
  if config.allowed_origins.contains(origin) {
    return true
  }
  config.allow_loopback_origins && is_loopback_origin(origin)
}

///|
fn is_media_token_char(ch : Char) -> Bool {
  (ch >= 'a' && ch <= 'z') ||
  (ch >= '0' && ch <= '9') ||
  ch == '-' ||
  ch == '.' ||
  ch == '+' ||
  ch == '_'
}

///|
fn is_json_content_type(content_type : String) -> Bool {
  let base = match content_type.split(";").head() {
    Some(part) => part.trim().to_owned().to_lower()
    None => content_type.trim().to_owned().to_lower()
  }
  let parts : Array[String] = []
  for part in base.split("/") {
    parts.push(part.to_owned())
  }
  if parts.length() != 2 {
    return false
  }
  let major = parts[0]
  let minor = parts[1]
  if major.length() == 0 || minor.length() == 0 {
    return false
  }
  for ch in major {
    if !is_media_token_char(ch) {
      return false
    }
  }
  for ch in minor {
    if !is_media_token_char(ch) {
      return false
    }
  }
  if major == "application" && minor == "json" {
    true
  } else {
    minor.has_suffix("+json") && minor.length() > 5
  }
}

///|
fn mcp_http_headers() -> Array[(String, String)] {
  [("cache-control", "no-store"), ("vary", "Origin, Authorization, Cookie")]
}

///|
fn mcp_problem(
  status : Int32,
  code : String,
  message : String,
  hint : String,
  extra_headers~ : Array[(String, String)] = [],
) -> @http.HttpResponse {
  let body = Json::object(
    Map([
      ("type", Json::string("urn:webbit:fault:\{code}")),
      ("title", Json::string(code)),
      ("status", Json::number(status.to_double())),
      ("code", Json::string(code)),
      ("detail", Json::string(message)),
      ("retryable", Json::boolean(false)),
      ("hint", Json::string(hint)),
    ]),
  )
  let headers : Array[(String, String)] = [
    ("content-type", "application/problem+json; charset=utf-8"),
    ("cache-control", "no-store"),
    ("vary", "Origin, Authorization, Cookie"),
  ]
  for h in extra_headers {
    headers.push(h)
  }
  @http.HttpResponse::new(status, Text(body.stringify()), headers~)
}

///|
/// Handle a stateless Streamable HTTP MCP request (`/mcp`).
/// Gate ordering (per MCP 2025-11-25):
/// 1. Unconditional `Origin` allowlist gate -> `403 mcp.origin_forbidden` BEFORE auth or verb.
/// 2. Supplied `MCP-Protocol-Version` header validation -> `400` across ALL verbs.
/// 3. Verb gate (`OPTIONS -> 204`, non-`POST -> 405 Allow: POST, OPTIONS`), JSON `Content-Type` (`415`), `Idempotency-Key` (`400`).
/// 4. Lazy `resolve_auth()` (Bearer / Cookie + CSRF) -> `401`/`403` on failure.
/// 5. Stateless JSON-RPC 2.0 dispatch sharing `deps` from `RouterConfig`.
/// Note: in this stateless HTTP profile, `notifications/cancelled` returns `202`
/// without cross-request in-flight task tracking; use STDIO `InFlightRegistry`
/// or stateful sessions for cooperative cancellation.
pub async fn[Env] McpServer::handle_http(
  self : McpServer[Env],
  env : Env,
  req : @http.HttpRequest,
  deps? : @core.RuntimeDeps,
  resolve_auth~ : async () -> @http.McpAuthOutcome = () => {
    @http.McpAuthOutcome::Allowed(None)
  },
) -> @http.HttpResponse {
  let origins = req.headers_all("origin")
  if origins.length() > 1 {
    return mcp_problem(
      403, "mcp.origin_forbidden", "multiple Origin headers are not allowed on /mcp",
      "Send at most one allowed Origin header.",
    )
  }
  if origins.length() == 1 && !is_allowed_mcp_origin(self.config, origins[0]) {
    return mcp_problem(
      403,
      "mcp.origin_forbidden",
      "Origin '\{origins[0]}' is not allowed to access /mcp",
      "Configure McpConfig::new(allowed_origins=[...]) or call from a trusted origin.",
    )
  }

  let version_headers = req.headers_all("mcp-protocol-version")
  let mut effective_version : String = if self.config.supported_versions.length() >
    0 {
    self.config.supported_versions[0]
  } else {
    "2025-11-25"
  }
  if version_headers.length() > 1 {
    return mcp_problem(
      400, "mcp.unsupported_protocol_version", "multiple MCP-Protocol-Version headers are not allowed",
      "Send a single supported MCP-Protocol-Version header.",
    )
  }
  if version_headers.length() == 1 {
    let ver = version_headers[0].trim().to_owned()
    if !self.config.supported_versions.contains(ver) {
      let supported = self.config.supported_versions.join(", ")
      return mcp_problem(
        400,
        "mcp.unsupported_protocol_version",
        "unsupported MCP-Protocol-Version '\{ver}'",
        "Use one of the supported protocol versions: \{supported}.",
      )
    }
    effective_version = ver
  }

  if req.verb == Options {
    return @http.HttpResponse::empty(204, headers=[
      ("allow", "POST, OPTIONS"),
      ("cache-control", "no-store"),
      ("vary", "Origin, Authorization, Cookie"),
    ])
  }
  if req.verb != Post {
    return @http.HttpResponse::problem(
      @spec.Fault::method_not_allowed([Post, Options]),
      extra_headers=[
        ("allow", "POST, OPTIONS"),
        ("cache-control", "no-store"),
        ("vary", "Origin, Authorization, Cookie"),
      ],
    )
  }

  let content_types = req.headers_all("content-type")
  if content_types.length() != 1 || !is_json_content_type(content_types[0]) {
    return mcp_problem(
      415, "http.unsupported_content_type", "POST /mcp requires a single Content-Type: application/json header",
      "Send Content-Type: application/json with a UTF-8 JSON-RPC 2.0 body.",
    )
  }

  let idem_headers = req.headers_all("idempotency-key")
  let header_replay_key : String? = if idem_headers.length() == 0 {
    None
  } else if idem_headers.length() > 1 {
    return mcp_problem(
      400, "input.duplicate_conflict", "multiple Idempotency-Key headers are not allowed",
      "Send at most one Idempotency-Key header.",
    )
  } else {
    let trimmed = idem_headers[0].trim().to_owned()
    if trimmed == "" {
      return mcp_problem(
        400, "string.min_length", "Idempotency-Key header must not be empty", "Provide a non-empty idempotency key or omit the header.",
      )
    }
    Some(trimmed)
  }

  let principal = match resolve_auth() {
    Allowed(p) => p
    Rejected(resp) => return resp
  }

  let raw_body = try @utf8.decode(req.body, ignore_bom=true) catch {
    _ =>
      return @http.HttpResponse::json(
        400,
        jsonrpc_err(
          None,
          -32700,
          "Parse error: request body is not valid UTF-8",
          protocol_version=effective_version,
        ),
        headers=mcp_http_headers(),
      )
  } noraise {
    s => s
  }

  let effective_deps = deps.unwrap_or(self.config.deps)
  match
    self.dispatch_raw(
      env,
      principal,
      raw_body,
      header_replay_key?,
      deps=effective_deps,
      protocol_version=effective_version,
    ) {
    Accepted | CancelRequested(_) =>
      @http.HttpResponse::empty(202, headers=mcp_http_headers())
    HttpBadRequest(err_json) =>
      @http.HttpResponse::json(400, err_json, headers=mcp_http_headers())
    Response(resp_json) =>
      @http.HttpResponse::json(200, resp_json, headers=mcp_http_headers())
  }
}

///|
/// Produce a closure ready to pass to `RouterConfig::new(mcp_handler=...)`.
/// Threads `RouterConfig.deps` and lazy auth directly into `handle_http`.
pub fn[Env] McpServer::http_handler(
  self : McpServer[Env],
) -> async (
  Env,
  @core.RuntimeDeps,
  async () -> @http.McpAuthOutcome,
  @http.HttpRequest,
) -> @http.HttpResponse {
  async fn(env, router_deps, resolve_auth, req) {
    self.handle_http(env, req, deps=router_deps, resolve_auth~)
  }
}
