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
/// Construct a `ServerInfo` payload reported in MCP `initialize` responses.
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
fn is_implemented_version(ver : String) -> Bool {
  ver == "2025-11-25" || ver == "2025-06-18"
}

///|
/// Configuration for `McpServer[Env]`.
/// A same-App HTTP mount uses `RouterConfig.deps`. External mounts,
/// standalone requests and STDIO sessions use this server's dependencies.
pub struct McpConfig {
  server_info : ServerInfo
  exposure : ExposureMode
  priv allowed_origins : Array[String]
  allow_loopback_origins : Bool
  priv supported_versions : Array[String]
  priv invalid_versions : Array[String]
  deps : @core.RuntimeDeps
  max_stdio_frame_bytes : Int32
  max_stdio_in_flight : Int32
}

///|
/// Build an `McpConfig` with defensive copies of `allowed_origins` and
/// validated `supported_versions`.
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
  let valid : Array[String] = []
  let invalid : Array[String] = []
  for raw in supported_versions {
    let v = raw.trim().to_owned()
    if is_implemented_version(v) {
      if !valid.contains(v) {
        valid.push(v)
      }
    } else if v != "" {
      invalid.push(v)
    }
  }
  let effective_versions = if valid.length() == 0 {
    default_supported_versions()
  } else {
    valid
  }
  {
    server_info,
    exposure,
    allowed_origins: allowed_origins.copy(),
    allow_loopback_origins,
    supported_versions: effective_versions,
    invalid_versions: invalid,
    deps,
    max_stdio_frame_bytes,
    max_stdio_in_flight,
  }
}

///|
/// Return a defensive copy of the configured allowed HTTP origins.
pub fn McpConfig::allowed_origins(self : McpConfig) -> Array[String] {
  self.allowed_origins.copy()
}

///|
/// Return a defensive copy of the active implemented MCP protocol versions.
pub fn McpConfig::supported_versions(self : McpConfig) -> Array[String] {
  self.supported_versions.copy()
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
/// Serialize a `JsonRpcId` back to JSON, preserving exact 64-bit integer repr.
pub fn JsonRpcId::to_json(self : JsonRpcId) -> Json {
  match self {
    Str(s) => Json::string(s)
    Int(n) => Json::number(n.to_double(), repr=n.to_string())
  }
}

///|
/// Result of dispatching a single JSON-RPC 2.0 message through `McpServer`.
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
/// Create a Sans-IO `McpServer[Env]` wrapping `app` with optional `McpConfig`.
pub fn[Env] McpServer::new(
  app : @core.App[Env],
  config~ : McpConfig = McpConfig::new(),
) -> McpServer[Env] {
  { app, config, }
}

///|
/// Verify standalone configuration and replay dependencies alongside `App::verify`.
pub fn[Env] McpServer::verify(
  self : McpServer[Env],
) -> Array[@core.VerifyIssue] {
  let issues = self.verify_config()
  issues.append(
    self.app.verify_replay(
      self.config.deps,
      http=false,
      mcp=true,
      has_identity=true,
    ),
  )
  issues
}

///|
/// HTTP mounts resolve their own effective dependencies in Router::verify.
fn[Env] McpServer::verify_config(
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
  for bad_ver in self.config.invalid_versions {
    issues.push(
      @core.VerifyIssue::new(
        op_name="mcp.config",
        code="verify.unsupported_mcp_version",
        message="configured MCP version '\{bad_ver}' is not implemented (supported: 2025-11-25, 2025-06-18)",
      ),
    )
  }
  issues
}
