///|
/// Tool listing and invocation strategy for MCP `tools/list` and `tools/call`.
/// - `Direct`: expose every caller-visible MCP-bound operation directly.
/// - `Progressive(threshold~)`: when caller-visible MCP tools exceed `threshold`,
///   both `tools/list` AND top-level `tools/call` expose ONLY the 3 progressive
///   meta-tools (`webbit_list_toolsets`, `webbit_describe_op`, `webbit_call_op`),
///   scoped strictly to `mcp_index`.
#derive(Debug, Eq)
pub(all) enum ExposureMode {
  Direct
  Progressive(threshold~ : Int32)
}

///|
/// MCP server identity reported in `initialize`.
#derive(Debug, Eq)
pub struct ServerInfo {
  name : String
  version : String
}

///|
pub fn ServerInfo::new(
  name~ : String = "webbit-mcp",
  version~ : String = "0.1.0",
) -> ServerInfo {
  { name, version, }
}

///|
/// Default MCP protocol versions supported, ordered newest-first.
/// Legacy `2025-03-26` (pre-header, JSON-RPC batching) is intentionally excluded.
pub fn default_supported_versions() -> Array[String] {
  ["2025-11-25", "2025-06-18"]
}

///|
/// Configuration for `McpServer[Env]`.
/// When mounted on `Router` via `mcp.http_handler()`, HTTP requests automatically
/// inherit `RouterConfig.deps` as the single source of truth for idempotency and
/// tracing; `deps` on `McpConfig` is used for standalone / STDIO sessions.
pub struct McpConfig {
  server_info : ServerInfo
  exposure : ExposureMode
  allowed_origins : Array[String]
  allow_loopback_origins : Bool
  supported_versions : Array[String]
  deps : @core.RuntimeDeps
  max_stdio_frame_bytes : Int32
  max_stdio_in_flight : Int32
}

///|
pub fn McpConfig::new(
  server_info~ : ServerInfo = ServerInfo::new(),
  exposure~ : ExposureMode = Direct,
  allowed_origins~ : Array[String] = [],
  allow_loopback_origins~ : Bool = true,
  supported_versions~ : Array[String] = default_supported_versions(),
  deps~ : @core.RuntimeDeps = @core.RuntimeDeps::default(),
  max_stdio_frame_bytes~ : Int32 = 1_048_576,
  max_stdio_in_flight~ : Int32 = 64,
) -> McpConfig {
  let effective_versions = if supported_versions.length() == 0 {
    default_supported_versions()
  } else {
    supported_versions
  }
  {
    server_info,
    exposure,
    allowed_origins,
    allow_loopback_origins,
    supported_versions: effective_versions,
    deps,
    max_stdio_frame_bytes,
    max_stdio_in_flight,
  }
}

///|
/// Validated non-null JSON-RPC 2.0 request identifier (string or exact signed
/// 64-bit integer parsed directly from JSON decimal repr without Double loss).
#derive(Debug, Eq, Hash)
pub(all) enum JsonRpcId {
  Str(String)
  Int(Int64)
}

///|
pub fn JsonRpcId::to_json(self : JsonRpcId) -> Json {
  match self {
    Str(s) => Json::string(s)
    Int(n) => Json::number(n.to_double(), repr=n.to_string())
  }
}

///|
/// Result of dispatching a single JSON-RPC 2.0 message (or 2025-03-26 batch)
/// through `McpServer`.
#derive(Debug, Eq)
pub(all) enum McpDispatchOutcome {
  Response(Json)
  HttpBadRequest(Json)
  Accepted
  CancelRequested(JsonRpcId)
}

///|
/// Pure Sans-IO MCP server projecting an `App[Env]` over Streamable HTTP and STDIO.
pub struct McpServer[Env] {
  app : @core.App[Env]
  config : McpConfig
}

///|
pub fn[Env] McpServer::new(
  app : @core.App[Env],
  config~ : McpConfig = McpConfig::new(),
) -> McpServer[Env] {
  { app, config, }
}

///|
/// Verify MCP server configuration invariants alongside `App::verify`.
pub fn[Env] McpServer::verify(
  self : McpServer[Env],
) -> Array[@core.VerifyIssue] {
  let issues : Array[@core.VerifyIssue] = []
  if self.config.exposure is Progressive(threshold~) && threshold < 0 {
    issues.push(
      @core.VerifyIssue::new(
        op_name="mcp.config",
        code="verify.invalid_mcp_threshold",
        message="Progressive threshold must be >= 0",
      ),
    )
  }
  if self.config.max_stdio_frame_bytes <= 0 {
    issues.push(
      @core.VerifyIssue::new(
        op_name="mcp.config",
        code="verify.invalid_mcp_stdio_limit",
        message="max_stdio_frame_bytes must be > 0",
      ),
    )
  }
  if self.config.max_stdio_in_flight <= 0 {
    issues.push(
      @core.VerifyIssue::new(
        op_name="mcp.config",
        code="verify.invalid_mcp_stdio_limit",
        message="max_stdio_in_flight must be > 0",
      ),
    )
  }
  for origin in self.config.allowed_origins {
    let lower = origin.to_lower()
    if !lower.has_prefix("http://") && !lower.has_prefix("https://") {
      issues.push(
        @core.VerifyIssue::new(
          op_name="mcp.config",
          code="verify.invalid_mcp_origin",
          message="allowed_origins entry '\{origin}' must include http:// or https:// scheme",
        ),
      )
    }
  }
  issues
}
